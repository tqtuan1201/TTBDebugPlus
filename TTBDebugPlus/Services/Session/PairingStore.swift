//
//  PairingStore.swift
//  DebugCore — PROTOCOL.md §6.1, §6.4; 2-TECH_DESIGN.md §5: what the Mac remembers about pairing
//
//  - `macId`: generated once, kept in the Keychain (never UserDefaults).
//  - `pairingSecret` per `deviceId` (32 bytes), one generic-password item each.
//  - Aliases: a path-specific key the Mac sees before the handshake (USB `udid`, …) → the
//    `deviceId` the device reported, so the next USB dial can sign `hello` with the right secret.
//
//  Thread-safe: every method may be called from any queue.
//

import Foundation
import Security

protocol PairingStore: AnyObject, Sendable {
    var macId: UUID { get }
    func secret(for deviceId: UUID) -> Data?
    func save(secret: Data, for deviceId: UUID)
    /// `unpair` (§6.4): forget the secret; the device is unpaired next time.
    func removeSecret(for deviceId: UUID)
    var pairedDeviceIds: Set<UUID> { get }
    func deviceId(forAlias alias: String) -> UUID?
    func setAlias(_ alias: String, deviceId: UUID)
    /// Every alias that names this device ("usb:<udid>", ...).
    func aliases(of deviceId: UUID) -> [String]
}

extension PairingStore {
    func isPaired(_ deviceId: UUID) -> Bool { secret(for: deviceId) != nil }
}

// MARK: - In memory (tests, previews)

final class InMemoryPairingStore: PairingStore, @unchecked Sendable {
    let macId: UUID
    private let lock = NSLock()
    private var secrets: [UUID: Data]
    private var aliases: [String: UUID] = [:]

    init(macId: UUID = UUID(), secrets: [UUID: Data] = [:]) {
        self.macId = macId
        self.secrets = secrets
    }

    func secret(for deviceId: UUID) -> Data? { lock.withLock { secrets[deviceId] } }
    func save(secret: Data, for deviceId: UUID) { lock.withLock { secrets[deviceId] = secret } }
    func removeSecret(for deviceId: UUID) { lock.withLock { _ = secrets.removeValue(forKey: deviceId) } }
    var pairedDeviceIds: Set<UUID> { lock.withLock { Set(secrets.keys) } }
    func deviceId(forAlias alias: String) -> UUID? { lock.withLock { aliases[alias] } }
    func setAlias(_ alias: String, deviceId: UUID) { lock.withLock { aliases[alias] = deviceId } }
    func aliases(of deviceId: UUID) -> [String] { lock.withLock { aliases.filter { $0.value == deviceId }.map(\.key) } }
}

// MARK: - File (Debug builds only)

/// Debug builds only: the same data as the Keychain store, in one JSON file with mode 0600
/// under Application Support. An ad-hoc signed Debug build changes code identity on every
/// rebuild, so the login keychain would prompt at each launch. Release never uses this.
final class FilePairingStore: PairingStore, @unchecked Sendable {
    private struct Snapshot: Codable {
        var macId: UUID
        var secrets: [UUID: Data] = [:]
        var aliases: [String: UUID] = [:]
    }

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TTBDebugPlus/debug-pairing.json")
    }

    let url: URL
    let macId: UUID
    private let lock = NSLock()
    private var snapshot: Snapshot

    init(url: URL = FilePairingStore.defaultURL) throws {
        self.url = url
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Snapshot.self, from: data) {
            snapshot = s
        } else {
            snapshot = Snapshot(macId: UUID())
        }
        macId = snapshot.macId
        try Self.write(snapshot, to: url)
    }

    func secret(for deviceId: UUID) -> Data? { lock.withLock { snapshot.secrets[deviceId] } }
    func save(secret: Data, for deviceId: UUID) { mutate { $0.secrets[deviceId] = secret } }
    func removeSecret(for deviceId: UUID) { mutate { $0.secrets.removeValue(forKey: deviceId) } }
    var pairedDeviceIds: Set<UUID> { lock.withLock { Set(snapshot.secrets.keys) } }
    func deviceId(forAlias alias: String) -> UUID? { lock.withLock { snapshot.aliases[alias] } }
    func setAlias(_ alias: String, deviceId: UUID) { mutate { $0.aliases[alias] = deviceId } }
    func aliases(of deviceId: UUID) -> [String] {
        lock.withLock { snapshot.aliases.filter { $0.value == deviceId }.map(\.key) }
    }

    private func mutate(_ change: (inout Snapshot) -> Void) {
        lock.withLock {
            let before = snapshot
            change(&snapshot)
            guard before.secrets != snapshot.secrets || before.aliases != snapshot.aliases else { return }
            try? Self.write(snapshot, to: url)
        }
    }

    private static func write(_ snapshot: Snapshot, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Keychain

/// Generic-password items under one service name, in the login keychain. The app is not
/// sandboxed (Developer ID), so no keychain-access-group entitlement is needed.
/// Everything is read once into memory; writes go to memory first, then to the Keychain.
final class KeychainPairingStore: PairingStore, @unchecked Sendable {
    static let defaultService = "com.tuantruong.TTBDebugPlus.pairing"
    private static let macIdAccount = "macId"
    private static let aliasesAccount = "aliases"
    private static let secretPrefix = "secret."

    enum KeychainError: Error, Equatable {
        case status(OSStatus)
    }

    let service: String
    let macId: UUID
    private let lock = NSLock()
    private var secrets: [UUID: Data] = [:]
    private var aliases: [String: UUID] = [:]
    /// Last Keychain write failure (shown in diagnostics; pairing still works for this run).
    private(set) var lastError: KeychainError?

    /// Throws when the Keychain cannot be read at all (locked, no access).
    init(service: String = KeychainPairingStore.defaultService) throws {
        self.service = service
        if let data = try Self.read(service: service, account: Self.macIdAccount),
           let text = String(data: data, encoding: .utf8), let id = UUID(uuidString: text) {
            macId = id
        } else {
            let id = UUID()
            try Self.write(Data(id.uuidString.utf8), service: service, account: Self.macIdAccount)
            macId = id
        }
        for (account, data) in try Self.readAll(service: service) {
            if account.hasPrefix(Self.secretPrefix),
               let id = UUID(uuidString: String(account.dropFirst(Self.secretPrefix.count))),
               data.count == SessionCrypto.secretSize {
                secrets[id] = data
            } else if account == Self.aliasesAccount,
                      let map = try? JSONDecoder().decode([String: UUID].self, from: data) {
                aliases = map
            }
        }
    }

    func secret(for deviceId: UUID) -> Data? { lock.withLock { secrets[deviceId] } }

    func save(secret: Data, for deviceId: UUID) {
        let changed = lock.withLock { () -> Bool in
            defer { secrets[deviceId] = secret }
            return secrets[deviceId] != secret
        }
        guard changed else { return }
        persist { try Self.write(secret, service: service, account: Self.secretPrefix + deviceId.uuidString) }
    }

    func removeSecret(for deviceId: UUID) {
        guard lock.withLock({ secrets.removeValue(forKey: deviceId) }) != nil else { return }
        persist { try Self.delete(service: service, account: Self.secretPrefix + deviceId.uuidString) }
    }

    var pairedDeviceIds: Set<UUID> { lock.withLock { Set(secrets.keys) } }

    func deviceId(forAlias alias: String) -> UUID? { lock.withLock { aliases[alias] } }

    func aliases(of deviceId: UUID) -> [String] { lock.withLock { aliases.filter { $0.value == deviceId }.map(\.key) } }

    func setAlias(_ alias: String, deviceId: UUID) {
        let snapshot = lock.withLock { () -> [String: UUID]? in
            guard aliases[alias] != deviceId else { return nil }
            aliases[alias] = deviceId
            return aliases
        }
        guard let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        persist { try Self.write(data, service: service, account: Self.aliasesAccount) }
    }

    /// Removes every item of this service (tests; a "forget all devices" action).
    func removeAll() throws {
        lock.withLock {
            secrets = [:]
            aliases = [:]
        }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }

    private func persist(_ write: () throws -> Void) {
        do { try write() } catch let e as KeychainError { lock.withLock { lastError = e } } catch {}
    }

    // MARK: SecItem

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        return out as? Data
    }

    /// The macOS file keychain refuses `kSecReturnData` with `kSecMatchLimitAll` (errSecParam):
    /// list the accounts first, then read each item.
    private static func readAll(service: String) throws -> [(String, Data)] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        let accounts = (out as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        return try accounts.compactMap { account in
            try read(service: service, account: account).map { (account, $0) }
        }
    }

    private static func write(_ data: Data, service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    private static func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
