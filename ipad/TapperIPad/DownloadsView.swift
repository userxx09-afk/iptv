import SwiftUI
import TapperCore

extension DownloadItem {
    /// "Downloading 42% · 1.2 GB of 2.9 GB" - the same wording as Fire TV.
    func statusText(wifiOnly: Bool) -> String {
        let done = DownloadStore.size(bytesDone)
        let amount = bytesTotal > 0 ? "\(done) of \(DownloadStore.size(bytesTotal))" : done
        switch state {
        case .waiting:
            return bytesDone > 0 ? "Waiting to carry on · \(amount)" : "Waiting to download"
        case .downloading:
            let net = NetworkMonitor.shared.state
            if !net.online { return "Waiting for internet · \(amount)" }
            if wifiOnly && net.expensive { return "Waiting for Wi-Fi · \(amount)" }
            if let fraction { return "Downloading \(Int(fraction * 100))% · \(amount)" }
            return bytesDone > 0 ? "Downloading · \(amount)" : "Starting download"
        case .paused:
            return bytesDone > 0 ? "Paused · \(amount)" : "Paused"
        case .done:
            return "Downloaded · \(done)" + (needsVLC ? " · plays in VLC" : "")
        case .failed:
            return error ?? "The download didn't finish."
        }
    }
}

/// Opens the share sheet for a saved file, where iOS lists VLC when it is
/// installed. Apps can't be handed a local file any more directly than that.
private struct OpenInVLC<Content: View>: View {
    let file: URL
    @ViewBuilder let label: () -> Content

    var body: some View {
        ShareLink(item: file) { label() }
    }
}

/// Pause, resume, try again, cancel or delete - whichever apply right now.
private struct DownloadActions: View {
    let item: DownloadItem
    private var store: DownloadStore { DownloadStore.shared }

    var body: some View {
        switch item.state {
        case .waiting, .downloading:
            Button { store.pause(item.id) } label: { Label("Pause download", systemImage: "pause") }
        case .paused:
            Button { store.resume(item.id) } label: { Label("Resume download", systemImage: "play") }
        case .failed:
            Button { store.resume(item.id) } label: { Label("Try again", systemImage: "arrow.clockwise") }
        case .done:
            if item.needsVLC, let file = store.file(for: item) {
                OpenInVLC(file: file) { Label("Open in VLC", systemImage: "play") }
            }
        }
        Button(role: .destructive) {
            store.remove(item.id)
        } label: {
            Label(item.state == .done ? "Delete download" : "Cancel download", systemImage: "trash")
        }
    }
}

/// The download part of a title's press-and-hold menu.
struct DownloadMenuItems: View {
    let channel: Channel
    let series: Channel?
    @ObservedObject private var store = DownloadStore.shared

    init(channel: Channel, series: Channel?) {
        self.channel = channel
        self.series = series
    }

    var body: some View {
        if let item = store.item(for: channel) {
            DownloadActions(item: item)
        } else if let reason = DownloadStore.blocked(channel) {
            Text("Can't download. \(reason)")
        } else {
            Button { store.start(channel, series: series) } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
    }
}

/// A small button at the end of an episode row: tap to download, or, once
/// it has started, to see what can be done with it.
struct DownloadIcon: View {
    let channel: Channel
    let series: Channel?
    @ObservedObject private var store = DownloadStore.shared

    init(channel: Channel, series: Channel?) {
        self.channel = channel
        self.series = series
    }

    var body: some View {
        Group {
            if store.item(for: channel) == nil && DownloadStore.blocked(channel) == nil {
                Button { store.start(channel, series: series) } label: { icon }
            } else {
                Menu { DownloadMenuItems(channel: channel, series: series) } label: { icon }
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }

    private var label: String {
        store.item(for: channel)?.statusText(wifiOnly: store.wifiOnly) ?? "Download"
    }

    @ViewBuilder
    private var icon: some View {
        if let item = store.item(for: channel) {
            switch item.state {
            case .done:
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.green)
            case .failed:
                Image(systemName: "exclamationmark.circle").foregroundStyle(Color.orange)
            case .paused:
                Image(systemName: "pause.circle").foregroundStyle(Color.blue)
            case .waiting:
                Image(systemName: "clock").foregroundStyle(Color.blue)
            case .downloading:
                Text(item.fraction.map { "\(Int($0 * 100))%" } ?? "...")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.blue)
            }
        } else {
            Image(systemName: DownloadStore.blocked(channel) == nil ? "arrow.down.circle" : "nosign")
                .foregroundStyle(Color.secondary)
        }
    }
}

/// The download button and progress on a film's own screen.
struct DownloadPanel: View {
    let channel: Channel
    @ObservedObject private var store = DownloadStore.shared

    init(channel: Channel) {
        self.channel = channel
    }

    var body: some View {
        if let item = store.item(for: channel) {
            VStack(alignment: .leading, spacing: 8) {
                Label(item.statusText(wifiOnly: store.wifiOnly), systemImage: symbol(item))
                    .font(.subheadline)
                    .foregroundStyle(item.state == .failed ? Color.orange : Color.secondary)
                if item.state != .done, let fraction = item.fraction {
                    ProgressBar(fraction: fraction, width: 200)
                }
                HStack(spacing: 12) { DownloadActions(item: item) }
                    .buttonStyle(.bordered)
            }
        } else if let reason = DownloadStore.blocked(channel) {
            Label("Can't be downloaded. \(reason)", systemImage: "nosign")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button { store.start(channel, series: nil) } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                if let format = DownloadStore.vlcFormat(channel) {
                    Text("This title is .\(format), which plays in the free VLC app. Once it is downloaded, tap Open in VLC.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func symbol(_ item: DownloadItem) -> String {
        switch item.state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle"
        case .paused: return "pause.circle"
        default: return "arrow.down.circle"
        }
    }
}

/// Everything saved on this iPad, and what is still on its way. Works with
/// no connection and whatever source is open.
struct DownloadsView: View {
    let onClose: () -> Void

    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var watch = WatchStore.shared
    @State private var playing: DownloadItem?

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    private var saved: [DownloadItem] { store.items.filter { $0.state == .done } }
    private var unfinished: [DownloadItem] { store.items.filter { $0.state != .done } }

    var body: some View {
        NavigationStack {
            List {
                if store.items.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No downloads yet")
                            .font(.headline)
                        Text("Open a movie and tap Download, or tap the arrow beside an episode. It is saved on this iPad to watch without internet.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }

                if !unfinished.isEmpty {
                    Section("Downloading") {
                        ForEach(unfinished) { item in
                            unfinishedRow(item)
                                .swipeActions {
                                    Button("Cancel", role: .destructive) { store.remove(item.id) }
                                }
                        }
                    }
                }

                if !saved.isEmpty {
                    Section("On this iPad") {
                        ForEach(saved) { item in
                            savedButton(item)
                                .contextMenu { DownloadActions(item: item) }
                                .swipeActions {
                                    Button("Delete", role: .destructive) { store.remove(item.id) }
                                }
                        }
                    }
                }

                Section {
                    Toggle("Download on Wi-Fi only", isOn: $store.wifiOnly)
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose)
                }
            }
        }
        .fullScreenCover(item: $playing) { item in
            if let channel = item.channel {
                PlayerView(channel: channel, seriesItem: item.series, download: item)
            }
        }
    }

    private var footer: String {
        var text = "Applies to downloads that start after you change it. Downloads run one at a time and carry on while the app is in the background. Swiping the app away stops them until you open it again."
        if store.items.contains(where: { $0.needsVLC }) {
            text += "\n\nTitles marked VLC are in a format the iPad's own player can't open. Tap one and choose VLC, a free app from the App Store. VLC keeps its own place in them, so they don't show under Continue."
        }
        if let free = store.freeSpace() {
            text += "\n\n\(DownloadStore.size(store.bytesUsed)) used by downloads, \(DownloadStore.size(free)) free on this iPad."
        }
        return text
    }

    private func titles(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.title)
                .font(.body)
                .foregroundStyle(Color.primary)
                .lineLimit(2)
            if let show = item.seriesTitle {
                Text(show)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(item.statusText(wifiOnly: store.wifiOnly))
                .font(.caption)
                .foregroundStyle(item.state == .failed ? Color.orange : Color.secondary)
        }
    }

    private func unfinishedRow(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            titles(item)
            if let fraction = item.fraction {
                ProgressBar(fraction: fraction, width: 240)
            }
            HStack(spacing: 12) { DownloadActions(item: item) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func savedButton(_ item: DownloadItem) -> some View {
        if item.needsVLC, let file = store.file(for: item) {
            OpenInVLC(file: file) { savedRow(item) }
        } else {
            Button { playing = item } label: { savedRow(item) }
        }
    }

    private func savedRow(_ item: DownloadItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "play.circle.fill")
                .font(.title2)
                .foregroundStyle(Color.blue)
            titles(item)
            Spacer()
            if let entry = watch.entry(channelId: item.channelId, source: item.sourceId) {
                if entry.watched {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                } else if entry.positionSec >= 30, !entry.isComplete {
                    ProgressBar(fraction: entry.fraction, width: 50)
                }
            }
        }
    }
}
