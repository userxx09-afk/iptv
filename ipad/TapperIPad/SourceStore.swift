import Foundation
import Security
import TapperCore

/// A configured content source. Mirrors Fire TV's TvSource (data/SourceStore.kt)
/// field-for-field - credentials live in CredentialVault below, never here, so a
/// plain UserDefaults dump of this struct never contains a subscription's
/// password, matching why Fire TV keeps the same split across two stores.
struct TvSource: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case m3u
        case xtream
        /// The Free TV lineup shared with GarysTV (GarysTvFeed). Built in.
        case freeTv
    }

    let id: String
    var name: String
    var kind: Kind
    /// M3U playlist URL, or Xtream host.
    var location: String
    /// Overrides whatever the playlist declares. The default playlist names
    /// two guides and the first one 404s, so this is a normal need, not an
    /// edge case - matches Fire TV's AddSourceScreen EPG field.
    var epgUrlOverride: String?
    var builtIn: Bool = false

    static let builtIn = TvSource(
        id: "iptv-org",
        name: "iptv-org (free)",
        kind: .m3u,
        location: "https://iptv-org.github.io/iptv/index.m3u",
        epgUrlOverride: nil,
        builtIn: true
    )

    /// Same shortcut Fire TV offers via its hidden ten-tap gesture on
    /// Settings (MainActivity.addHiddenXtreamSource) - same id, name, host
    /// and credentials, so this lines up with the Android side exactly.
    /// Shown by default here rather than hidden, per request. Not marked
    /// builtIn: like on Fire TV, it's an ordinary, removable source once
    /// added - only iptv-org above is permanent.
    /// About 140 free US channels, kept in the GarysTV public repo - the
    /// same Free TV source Fire TV has.
    static let freeTv = TvSource(
        id: "free-tv",
        name: "Free TV",
        kind: .freeTv,
        location: "",
        epgUrlOverride: nil,
        builtIn: false
    )

    static let prime4tv = TvSource(
        id: "xtream-prime4tv-hidden",
        name: "Old Prime4TV",
        kind: .xtream,
        location: "http://line.prime4tv.com",
        epgUrlOverride: nil,
        builtIn: false
    )

    /// The two newer Prime accounts. Both accept any of the provider's server
    /// addresses; line.prime-43.com is used for each.
    static let primeAccount1 = TvSource(
        id: "xtream-prime-account-1",
        name: "Prime Account 1",
        kind: .xtream,
        location: "http://line.prime-43.com",
        epgUrlOverride: nil,
        builtIn: false
    )

    static let primeAccount2 = TvSource(
        id: "xtream-prime-account-2",
        name: "Prime Account 2",
        kind: .xtream,
        location: "http://line.prime-43.com",
        epgUrlOverride: nil,
        builtIn: false
    )
}

/// Stores the list of configured sources and which one is active. Plain
/// UserDefaults + JSON - same shape as Fire TV's SharedPreferences-backed
/// SourceStore. Nothing stored here is sensitive; that's CredentialVault's
/// job, for Xtream usernames/passwords only.
final class SourceStore {
    static let shared = SourceStore()

    private let defaults = UserDefaults.standard
    private let sourcesKey = "tapper.sources"
    private let activeKey = "tapper.activeSourceId"
    private let seededPrime4tvKey = "tapper.seededPrime4tv"
    private let seededPrimeAccountsKey = "tapper.seededPrimeAccounts"

    private init() {
        seedPrime4tvIfNeeded()
        renameOldPrime4tv()
        seedPrimeAccountsIfNeeded()
    }

    /// The original panel was relabelled "Old Prime4TV" when the two newer
    /// accounts were added. A copy added earlier under the old label is
    /// renamed in place - same id, so credentials and history stay attached.
    private func renameOldPrime4tv() {
        var list = rawSources()
        guard let i = list.firstIndex(where: { $0.id == TvSource.prime4tv.id && $0.name == "Prime4TV" }) else { return }
        list[i].name = TvSource.prime4tv.name
        saveRaw(list)
    }

    /// Adds the two newer Prime accounts once, the first time this runs on a
    /// device. Same one-time flag approach as Prime4TV above, so removing
    /// either one sticks.
    private func seedPrimeAccountsIfNeeded() {
        guard !defaults.bool(forKey: seededPrimeAccountsKey) else { return }
        defaults.set(true, forKey: seededPrimeAccountsKey)
        var current = rawSources()
        let accounts: [(TvSource, String, String)] = [
            (TvSource.primeAccount1, "5da5827d33", "3901889afd39"),
            (TvSource.primeAccount2, "3250e96279", "30f470082b39"),
        ]
        for (source, user, pass) in accounts where !current.contains(where: { $0.id == source.id }) {
            CredentialVault.put(sourceId: source.id, username: user, password: pass)
            current.append(source)
        }
        saveRaw(current)
    }

    /// Adds Prime4TV (with its credentials) exactly once, the first time
    /// this runs on a device, so it shows up alongside iptv-org without
    /// waiting on the user to add it by hand. Gated on its own flag rather
    /// than folded into the read path in `all()` below, so removing it
    /// afterward (it's an ordinary, removable source - see TvSource.prime4tv)
    /// sticks instead of being silently re-added on the next launch.
    private func seedPrime4tvIfNeeded() {
        guard !defaults.bool(forKey: seededPrime4tvKey) else { return }
        defaults.set(true, forKey: seededPrime4tvKey)
        let current = rawSources()
        guard !current.contains(where: { $0.id == TvSource.prime4tv.id }) else { return }
        CredentialVault.put(sourceId: TvSource.prime4tv.id, username: "70405ae64f", password: "ae1752cd23")
        saveRaw(current + [TvSource.prime4tv])
    }

    private func rawSources() -> [TvSource] {
        guard
            let data = defaults.data(forKey: sourcesKey),
            let list = try? JSONDecoder().decode([TvSource].self, from: data)
        else { return [] }
        return list
    }

    private func saveRaw(_ sources: [TvSource]) {
        guard let data = try? JSONEncoder().encode(sources) else { return }
        defaults.set(data, forKey: sourcesKey)
        scopeLock.lock()
        scopes = nil
        scopeLock.unlock()
    }

    private let scopeLock = NSLock()
    private var scopes: [String: String]?

    /// What a source's favorites and watch progress are filed under: the
    /// provider for an Xtream login, so every login to the same service
    /// shares them, and the source itself for anything else (or a source
    /// that has been removed). Asked for every row of a list, so the answers
    /// are kept until the sources change. Same rule as Fire TV's
    /// SourceStore.scopeOf.
    func scope(of sourceId: String) -> String {
        scopeLock.lock()
        defer { scopeLock.unlock() }
        if let scopes { return scopes[sourceId] ?? sourceId }
        var map: [String: String] = [:]
        for source in all() where source.kind == .xtream {
            map[source.id] = Failover.shared.providerKey(location: source.location)
        }
        scopes = map
        return map[sourceId] ?? sourceId
    }

    func all() -> [TvSource] {
        var list = rawSources()
        // The built-in source is never removable - deleting it would leave a
        // new user with no obvious way back in, same reasoning as Fire TV.
        if !list.contains(where: { $0.builtIn }) { list.insert(.builtIn, at: 0) }
        // Free TV is always offered too, right after it.
        if !list.contains(where: { $0.id == TvSource.freeTv.id }) {
            list.insert(.freeTv, at: min(1, list.count))
        }
        return list
    }

    func save(_ sources: [TvSource]) {
        saveRaw(sources)
    }

    func add(_ source: TvSource) {
        save(all().filter { $0.id != source.id } + [source])
    }

    func remove(id: String) {
        save(all().filter { $0.id != id || $0.builtIn || $0.id == TvSource.freeTv.id })
    }

    var activeId: String {
        get { defaults.string(forKey: activeKey) ?? TvSource.builtIn.id }
        set { defaults.set(newValue, forKey: activeKey) }
    }

    func active() -> TvSource {
        all().first { $0.id == activeId } ?? .builtIn
    }
}

/// Xtream credentials, kept out of UserDefaults entirely - an Xtream
/// username and password ride along in every stream URL, so a plaintext
/// copy on disk is effectively a resellable subscription for anyone with
/// access to the device's files. Mirrors Fire TV's CredentialVault (Android
/// Keystore-backed EncryptedSharedPreferences) using the iOS Keychain, its
/// direct platform equivalent - same reasoning, same guarantee.
enum CredentialVault {
    private static let service = "io.tapper.ipad.credentials"

    static func put(sourceId: String, username: String, password: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId,
        ]
        // Delete-then-add rather than update: simpler than branching on
        // whether an item already exists, and this is called rarely enough
        // (once per source add/edit) that the extra round trip costs nothing.
        SecItemDelete(query as CFDictionary)

        var attributes = query
        attributes[kSecValueData as String] = Data(password.utf8)
        // The username has nowhere else to live alongside the password in a
        // single generic-password item, so it rides in kSecAttrGeneric -
        // this field is opaque/unindexed storage, exactly what's needed here.
        attributes[kSecAttrGeneric as String] = Data(username.utf8)
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func get(sourceId: String) -> (username: String, password: String)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard
            status == errSecSuccess,
            let item = result as? [String: Any],
            let passwordData = item[kSecValueData as String] as? Data,
            let usernameData = item[kSecAttrGeneric as String] as? Data,
            let password = String(data: passwordData, encoding: .utf8),
            let username = String(data: usernameData, encoding: .utf8)
        else { return nil }
        return (username, password)
    }

    static func delete(sourceId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: sourceId,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
