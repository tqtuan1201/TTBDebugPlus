//
//  PairingStoreTests.swift
//  DebugCoreTests — C5: what the Mac remembers about pairing (macId, secrets, aliases)
//

import Foundation
import Security
import XCTest
@testable import DebugCore

final class PairingStoreTests: XCTestCase {
    func testInMemoryStore() {
        let store = InMemoryPairingStore()
        let device = UUID()
        let secret = SessionCrypto.makePairingSecret()
        XCTAssertFalse(store.isPaired(device))
        store.save(secret: secret, for: device)
        XCTAssertEqual(store.secret(for: device), secret)
        XCTAssertEqual(store.pairedDeviceIds, [device])
        store.setAlias("usb:udid-1", deviceId: device)
        XCTAssertEqual(store.deviceId(forAlias: "usb:udid-1"), device)
        store.removeSecret(for: device)
        XCTAssertFalse(store.isPaired(device))
    }

    func testKeychainRoundTrip() throws {
        let service = "com.tuantruong.TTBDebugPlus.tests.\(UUID().uuidString)"
        let first: KeychainPairingStore
        do {
            first = try KeychainPairingStore(service: service)
        } catch let KeychainPairingStore.KeychainError.status(status)
            where status == errSecInteractionNotAllowed || status == errSecMissingEntitlement
            || status == errSecNotAvailable || status == errSecNoSuchKeychain {
            throw XCTSkip("Keychain not available here (OSStatus \(status))")
        }
        defer { try? first.removeAll() }

        let device = UUID()
        let secret = SessionCrypto.makePairingSecret()
        first.save(secret: secret, for: device)
        first.setAlias("usb:udid-1", deviceId: device)
        XCTAssertNil(first.lastError)

        // A new instance (next launch) reads the same macId, secret and alias.
        let second = try KeychainPairingStore(service: service)
        XCTAssertEqual(second.macId, first.macId, "macId is generated once")
        XCTAssertEqual(second.secret(for: device), secret)
        XCTAssertEqual(second.deviceId(forAlias: "usb:udid-1"), device)

        second.removeSecret(for: device)
        let third = try KeychainPairingStore(service: service)
        XCTAssertNil(third.secret(for: device), "unpair forgets the secret")
        XCTAssertEqual(third.macId, first.macId)
    }
}
