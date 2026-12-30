import Foundation
import TapperCore
import UIKit

/// One film or episode saved (or being saved) on this iPad.
struct DownloadItem: Codable, Identifiable, Equatable {
    enum State: String, Codable {
        /// In line, or about to carry on after a dropped connection.
        case waiting
        case downloading
        case paused
        case done
        case failed
    }

    /// "scope|channelId", the same key as WatchEntry: every login to one
    /// provider shares its downloads, and ids that repeat between providers
    /// stay apart.
    let id: String
    /// The source it was downloaded from, so progress is filed under it even
    /// when another source is open.
    let sourceId: String
    let channelId: String
    let title: String
    let seriesTitle: String?
    /// The channel (and the show, for an episode) as CatalogueCodec text:
    /// Swift never builds a Kotlin Channel itself.
    let channelLine: String
    let seriesLine: String?
    /// The file's name inside the Downloads folder. Never a full path: iOS
    /// moves the app's folder when the app is updated.
    /// Changed once, if the file turns out to be another format than its
    /// address said.
    var fileName: String
    let added: Date

    var state: State = .waiting
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    var error: String?

    var fraction: Double? {
        guard bytesTotal > 0 else { return nil }
        return min(max(Double(bytesDone) / Double(bytesTotal), 0), 1)
    }

    /// Saved in a format AVPlayer can't open (.mkv, .avi...): it is handed to
    /// the VLC app to play.
    var needsVLC: Bool { !DownloadStore.playsHere(fileName) }

    var channel: Channel? { CatalogueCodec.shared.decode(line: channelLine) }
    var series: Channel? { seriesLine.flatMap { CatalogueCodec.shared.decode(line: $0) } }
}

/// Saves films and episodes on this iPad for watching without internet - the
/// counterpart of Fire TV's Downloader.kt.
///
/// On-demand titles from an IPTV provider are ordinary files on a web server,
/// so a download is one HTTP fetch. It runs in a background URLSession: iOS
/// itself does the transfer, so it carries on with the app in the background
/// or the iPad locked, waits out a lost connection, and picks up where it
/// stopped. Downloads run one at a time, because many plans allow only one or
/// two connections.
///
/// Formats AVPlayer can't open, chiefly .mkv, are saved all the same and
/// played by the VLC app (see DownloadItem.needsVLC). What can't be saved is a
/// title served as HLS, which is small pieces rather than a file.
///
/// Main thread only: the session's delegate queue is the main queue, and
/// everything else here is called from views.
final class DownloadStore: NSObject, ObservableObject {
    static let shared = DownloadStore()

    static let sessionId = "io.tapper.ipad.downloads"
    private static let maxAttempts = 4
    /// Kept free so a finished download doesn't leave the iPad full.
    private static let spaceMargin: Int64 = 200 * 1024 * 1024

    /// Newest first.
    @Published private(set) var items: [DownloadItem] = []

    /// Leave mobile data and hotspots alone. On by default: a film is often
    /// several gigabytes.
    @Published var wifiOnly: Bool {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: Self.wifiOnlyKey) }
    }
    private static let wifiOnlyKey = "tapper.downloads.wifiOnly"

    /// iOS's "you can suspend me again" callback, handed over when it wakes
    /// the app for a finished download (see AppDelegate).
    var backgroundEventsDone: (() -> Void)?

    private let folder: URL
    private let indexURL: URL
    private var session: URLSession!
    private var tasks: [String: URLSessionDownloadTask] = [:]
    /// Paused, but the resume data hasn't arrived from the session yet.
    private var pausing: Set<String> = []
    private var attempts: [String: Int] = [:]
    /// Bytes at the last failure, to tell a download that is getting
    /// somewhere from one that isn't.
    private var bytesAtFailure: [String: Int64] = [:]
    /// This attempt was started from resume data.
    private var resumed: Set<String> = []
    private var checked: Set<String> = []
    private var lastPublish = Date.distantPast
    private var lastSave = Date.distantPast
    /// False until the transfers iOS kept going while the app was closed have
    /// been matched up; starting anything before that could fetch it twice.
    private var ready = false
    /// iOS delivered everything it had for this wake-up.
    private var eventsFinished = false

    private override init() {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        var dir = base.appendingPathComponent("Downloads", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Films must not end up in the owner's iCloud backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        folder = dir
        indexURL = dir.appendingPathComponent("index.json")
        wifiOnly = UserDefaults.standard.object(forKey: DownloadStore.wifiOnlyKey) as? Bool ?? true
        super.init()

        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = saved
        }

        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionId)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)

        session.getAllTasks { [weak self] running in
            // A moment later, so results for transfers that ended while the
            // app was closed are delivered first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self?.matchUp(running)
            }
        }
    }

    // MARK: - Reading

    static func id(for channel: Channel) -> String {
        "\(SourceStore.shared.scope(of: SourceStore.shared.activeId))|\(channel.id)"
    }

    func item(for channel: Channel) -> DownloadItem? {
        guard !items.isEmpty else { return nil }
        let id = Self.id(for: channel)
        return items.first { $0.id == id }
    }

    /// The saved file, once the download has finished.
    func file(for item: DownloadItem) -> URL? {
        guard item.state == .done else { return nil }
        let url = folder.appendingPathComponent(item.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The saved file for this app's own player: nil when only VLC can play it.
    func file(for channel: Channel) -> URL? {
        item(for: channel).flatMap { $0.needsVLC ? nil : file(for: $0) }
    }

    /// Why this title can't be saved, or nil when it can.
    static func blocked(_ channel: Channel) -> String? {
        guard let address = channel.primaryUrl, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return "This title has no file to download."
        }
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" { return hlsReason }
        return nil
    }

    private static let playable: Set<String> = ["mp4", "m4v", "mov"]
    private static let vlcOnly: Set<String> = [
        "mkv", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "ts", "vob",
    ]

    /// Whether the iPad's own player can open a saved file of this name.
    static func playsHere(_ fileName: String) -> Bool {
        playable.contains((fileName as NSString).pathExtension.lowercased())
    }

    /// The title's format when it takes VLC to play it, or nil.
    static func vlcFormat(_ channel: Channel) -> String? {
        guard let address = channel.primaryUrl, let url = URL(string: address) else { return nil }
        let ext = url.pathExtension.lowercased()
        return vlcOnly.contains(ext) ? ext : nil
    }

    /// The title, readable in VLC's own list, plus a few characters that keep
    /// two of the same name apart.
    private static func fileName(for title: String, ext: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -"))
        let safe = String(String.UnicodeScalarView(title.unicodeScalars.filter { allowed.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        let base = safe.isEmpty ? "download" : String(safe.prefix(60))
        let known = playable.contains(ext) || vlcOnly.contains(ext)
        return "\(base)-\(UUID().uuidString.prefix(8)).\(known ? ext : "mp4")"
    }
    private static let hlsReason =
        "This title streams in small pieces (HLS), which can't be saved."

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var bytesUsed: Int64 {
        items.filter { $0.state == .done }.reduce(0) { $0 + $1.bytesDone }
    }

    func freeSpace() -> Int64? {
        // Read through a fresh URL: resource values are cached on the URL.
        let url = URL(fileURLWithPath: folder.path, isDirectory: true)
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    // MARK: - Actions

    func start(_ channel: Channel, series: Channel?) {
        guard Self.blocked(channel) == nil, item(for: channel) == nil,
              let address = channel.primaryUrl, let url = URL(string: address) else { return }
        let ext = url.pathExtension.lowercased()
        let item = DownloadItem(
            id: Self.id(for: channel),
            sourceId: SourceStore.shared.activeId,
            channelId: channel.id,
            title: channel.name,
            seriesTitle: series?.name,
            channelLine: CatalogueCodec.shared.encode(channel: channel),
            seriesLine: series.map { CatalogueCodec.shared.encode(channel: $0) },
            fileName: Self.fileName(for: channel.name, ext: ext),
            added: Date()
        )
        items.insert(item, at: 0)
        save()
        AppLog.shared.log("DOWNLOAD", "Added \"\(item.title)\"")
        pump()
    }

    func pause(_ id: String) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .downloading || item.state == .waiting else { return }
        update(id) { $0.state = .paused }
        save()
        if let task = tasks.removeValue(forKey: id) {
            pausing.insert(id)
            task.cancel(byProducingResumeData: { [weak self] data in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pausing.remove(id)
                    // Cancelled in the meantime: nothing to keep.
                    if self.items.contains(where: { $0.id == id }) { self.keepResumeData(data, id: id) }
                    self.pump()
                }
            })
        }
        pump()
    }

    /// Carries on a paused download, or tries a failed one again.
    func resume(_ id: String) {
        guard let item = items.first(where: { $0.id == id }),
              item.state == .paused || item.state == .failed else { return }
        attempts[id] = nil
        bytesAtFailure[id] = nil
        update(id) {
            $0.state = .waiting
            $0.error = nil
        }
        save()
        pump()
    }

    /// Cancels a download, or deletes a finished one, with its file.
    func remove(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        tasks.removeValue(forKey: id)?.cancel()
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(item.fileName))
        dropResumeData(item)
        attempts[id] = nil
        bytesAtFailure[id] = nil
        items.removeAll { $0.id == id }
        save()
        pump()
    }

    // MARK: - Queue

    /// Starts the next download in line, oldest first, when none is running.
    private func pump(after delay: TimeInterval = 0) {
        guard ready, !items.contains(where: { $0.state == .downloading }),
              let next = items.last(where: { $0.state == .waiting && !pausing.contains($0.id) }) else { return }
        guard let stream = next.channel?.streams.first, let url = URL(string: stream.url) else {
            fail(next.id, "This title has no file to download.")
            return
        }

        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeURL(next)) {
            task = session.downloadTask(withResumeData: data)
            resumed.insert(next.id)
            // Used once; a drop from here hands over newer data.
            dropResumeData(next)
        } else {
            var request = URLRequest(url: url)
            request.setValue("TapperIPTV/0.3", forHTTPHeaderField: "User-Agent")
            for (name, value) in stream.headers { request.setValue(value, forHTTPHeaderField: name) }
            request.allowsExpensiveNetworkAccess = !wifiOnly
            request.allowsCellularAccess = !wifiOnly
            task = session.downloadTask(with: request)
            resumed.remove(next.id)
        }
        task.taskDescription = next.id
        if delay > 0 { task.earliestBeginDate = Date().addingTimeInterval(delay) }
        checked.remove(next.id)
        tasks[next.id] = task
        update(next.id) {
            $0.state = .downloading
            $0.error = nil
        }
        save()
        task.resume()
    }

    /// After a launch: adopt the transfers iOS kept running, and put back in
    /// line anything that was running but no longer is.
    private func matchUp(_ running: [URLSessionTask]) {
        for case let task as URLSessionDownloadTask in running
        where task.state == .running || task.state == .suspended {
            guard let id = task.taskDescription,
                  let item = items.first(where: { $0.id == id }),
                  item.state == .downloading, tasks[id] == nil else {
                // Its download was cancelled, paused or replaced since.
                let owner = task.taskDescription ?? ""
                if items.contains(where: { $0.id == owner && $0.state == .paused }) {
                    task.cancel(byProducingResumeData: { [weak self] data in
                        DispatchQueue.main.async { self?.keepResumeData(data, id: owner) }
                    })
                } else if tasks[owner] !== task {
                    task.cancel()
                }
                continue
            }
            tasks[id] = task
        }
        for item in items where item.state == .downloading && tasks[item.id] == nil {
            update(item.id) { $0.state = .waiting }
        }
        // A file iOS or a restore removed: offer the download again.
        for item in items where item.state == .done && file(for: item) == nil {
            update(item.id) {
                $0.state = .failed
                $0.error = "The saved file is gone. Try again to download it."
                $0.bytesDone = 0
            }
        }
        ready = true
        save()
        pump()
        finishBackgroundEvents()
    }

    private func fail(_ id: String, _ reason: String) {
        tasks[id] = nil
        if let item = items.first(where: { $0.id == id }) {
            AppLog.shared.log("DOWNLOAD", "\"\(item.title)\" failed: \(reason)")
        }
        update(id) {
            $0.state = .failed
            $0.error = reason
        }
        save()
        pump()
    }

    /// Puts a dropped download back in line, a few times, with a pause.
    private func retry(_ id: String, reason: String) {
        tasks[id] = nil
        guard let item = items.first(where: { $0.id == id }) else { return }
        // A long film over a poor connection drops many times; only drops
        // with nothing gained in between count towards giving up.
        if item.bytesDone > (bytesAtFailure[id] ?? 0) + 10_000_000 { attempts[id] = 0 }
        bytesAtFailure[id] = item.bytesDone
        let count = (attempts[id] ?? 0) + 1
        attempts[id] = count
        guard count < Self.maxAttempts else {
            fail(id, reason)
            return
        }
        AppLog.shared.log("DOWNLOAD", "\"\(item.title)\" dropped (\(reason)), trying again")
        update(id) { $0.state = .waiting }
        save()
        pump(after: 5)
    }

    // MARK: - Files

    private func resumeURL(_ item: DownloadItem) -> URL {
        folder.appendingPathComponent(item.fileName + ".resume")
    }

    private func keepResumeData(_ data: Data?, id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if let data {
            try? data.write(to: resumeURL(item), options: .atomic)
        } else {
            // The provider's server can't continue a file: it starts again.
            update(id) { $0.bytesDone = 0 }
            save()
        }
    }

    private func dropResumeData(_ item: DownloadItem) {
        try? FileManager.default.removeItem(at: resumeURL(item))
    }

    private func update(_ id: String, _ change: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[i]
        change(&item)
        if item != items[i] { items[i] = item }
    }

    private func save() {
        lastSave = Date()
        guard let data = try? JSONEncoder().encode(items) else { return }
        do {
            try data.write(to: indexURL, options: .atomic)
        } catch {
            AppLog.shared.log("DOWNLOAD", "Couldn't save the list: \(error.localizedDescription)")
        }
    }

    // MARK: - Checking what arrives

    private static func httpReason(_ code: Int) -> String {
        switch code {
        case 401, 403:
            return "The provider turned the download down (\(code)). Your plan may allow only one connection at a time, so stop watching on other devices and try again."
        case 404, 410:
            return "The provider no longer has this title (\(code))."
        case 429, 458, 509:
            return "The provider says too many connections are open (\(code)). Try again when nothing else is playing."
        case 500...599:
            return "The provider's server had a problem (\(code)). Try again later."
        default:
            return "The provider answered \(code)."
        }
    }

    private static func firstBytes(of file: URL) -> [UInt8] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        return [UInt8]((try? handle.read(upToCount: 16)) ?? Data())
    }

    /// What is wrong with a finished file, judged by its first bytes, or nil.
    /// Providers do serve error pages as downloads.
    private static func problem(_ head: [UInt8]) -> String? {
        func starts(_ text: String) -> Bool { head.starts(with: Array(text.utf8)) }
        if head.isEmpty { return "The provider sent an empty file." }
        if starts("#EXTM3U") { return hlsReason }
        if starts("<") || starts("{") { return "The provider sent a web page instead of the film. Try again later." }
        return nil
    }

    /// The format of a file that calls itself .mp4 but isn't one, or nil.
    /// Providers do mislabel files, and VLC should get it, not AVPlayer.
    private static func trueFormat(_ head: [UInt8]) -> String? {
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "mkv" }
        if head.starts(with: Array("RIFF".utf8)) { return "avi" }
        if head.starts(with: Array("FLV".utf8)) { return "flv" }
        if head.first == 0x47 { return "ts" }
        return nil
    }

    /// Whether a delegate call is about the transfer in use, not an older one
    /// for the same title.
    private func isCurrent(_ task: URLSessionTask, _ id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id }), item.state == .downloading else { return false }
        guard let current = tasks[id] else {
            // Before the match-up after a launch, nothing is adopted yet.
            return !ready
        }
        return current.taskIdentifier == task.taskIdentifier
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadStore: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription, isCurrent(downloadTask, id) else { return }

        // Once per attempt: stop early when it can't fit.
        if totalBytesExpectedToWrite > 0, checked.insert(id).inserted {
            let needed = totalBytesExpectedToWrite - totalBytesWritten
            if let free = freeSpace(), free < needed + Self.spaceMargin {
                downloadTask.cancel()
                fail(id, "Not enough room on this iPad: it needs \(Self.size(needed)) more and \(Self.size(free)) is free.")
                return
            }
        }

        let now = Date()
        guard now.timeIntervalSince(lastPublish) >= 1 else { return }
        lastPublish = now
        update(id) {
            $0.bytesDone = totalBytesWritten
            $0.bytesTotal = max(totalBytesExpectedToWrite, 0)
        }
        if now.timeIntervalSince(lastSave) > 15 { save() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription, isCurrent(downloadTask, id),
              let item = items.first(where: { $0.id == id }) else { return }
        tasks[id] = nil

        if let code = (downloadTask.response as? HTTPURLResponse)?.statusCode, !(200...299).contains(code) {
            if resumed.remove(id) != nil {
                // Providers redirect to addresses that expire, and a resumed
                // download goes back to the old one. Ask for a new one.
                AppLog.shared.log("DOWNLOAD", "\"\(item.title)\" couldn't carry on (\(code)), starting again")
                dropResumeData(item)
                update(id) {
                    $0.state = .waiting
                    $0.bytesDone = 0
                }
                save()
                pump()
            } else {
                fail(id, Self.httpReason(code))
            }
            return
        }
        let head = Self.firstBytes(of: location)
        if let problem = Self.problem(head) {
            fail(id, problem)
            return
        }

        // The temporary file is gone once this method returns.
        var name = item.fileName
        if Self.playsHere(name), let format = Self.trueFormat(head) {
            name = (name as NSString).deletingPathExtension + "." + format
        }
        let target = folder.appendingPathComponent(name)
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            fail(id, "Couldn't save the file: \(error.localizedDescription)")
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
        dropResumeData(item)
        attempts[id] = nil
        bytesAtFailure[id] = nil
        update(id) {
            $0.state = .done
            $0.fileName = name
            $0.error = nil
            $0.bytesDone = size ?? $0.bytesTotal
            $0.bytesTotal = $0.bytesDone
        }
        save()
        AppLog.shared.log("DOWNLOAD", "Finished \"\(item.title)\"")
        pump()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success was dealt with above; a pause or cancel is no longer current.
        guard let error = error as NSError?, let id = task.taskDescription, isCurrent(task, id) else { return }
        keepResumeData(error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, id: id)

        switch error.code {
        case NSURLErrorCancelled:
            // The app was swiped away, which ends its transfers. Not a fault.
            tasks[id] = nil
            update(id) { $0.state = .waiting }
            save()
            pump()
        case NSURLErrorCannotWriteToFile, NSURLErrorCannotCreateFile:
            fail(id, "This iPad ran out of space.")
        default:
            retry(id, reason: error.localizedDescription)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        eventsFinished = true
        finishBackgroundEvents()
    }

    /// Lets iOS suspend the app again - but, after a cold start in the
    /// background, not before the next download in line has been started.
    private func finishBackgroundEvents() {
        guard ready, eventsFinished else { return }
        eventsFinished = false
        let done = backgroundEventsDone
        backgroundEventsDone = nil
        done?()
    }
}

/// Only here for the one callback SwiftUI's App has no place for: iOS waking
/// the app because a background download finished.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadStore.sessionId else {
            completionHandler()
            return
        }
        DownloadStore.shared.backgroundEventsDone = completionHandler
    }
}
