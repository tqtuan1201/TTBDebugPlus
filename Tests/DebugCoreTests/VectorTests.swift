//
//  VectorTests.swift
//  DebugCoreTests — Protocol/fixtures/vectors.json (varint, HKDF, relay room, pairing URI)
//

import CryptoKit
import XCTest
@testable import DebugCore

final class VectorTests: XCTestCase {
    private var v: [String: Any] { FixtureStore.vectors }

    func testVarintVectors() throws {
        let rows = try XCTUnwrap(v["varint"] as? [[String: Any]])
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let value = try XCTUnwrap((row["value"] as? NSNumber)?.uint64Value)
            let hex = try XCTUnwrap(row["hex"] as? String)
            XCTAssertEqual(Varint.encode(value).hexString, hex, "\(value)")
            XCTAssertEqual(Varint.size(of: value), hex.count / 2, "\(value)")
            XCTAssertEqual(try Varint.decodeExact(Data(hexString: hex)!), value, hex)
        }
    }

    func testVarintInvalidVectors() throws {
        let rows = try XCTUnwrap(v["varintInvalid"] as? [[String: Any]])
        for row in rows {
            let hex = try XCTUnwrap(row["hex"] as? String)
            let expected = try XCTUnwrap(row["error"] as? String)
            XCTAssertThrowsError(try Varint.decodeExact(Data(hexString: hex)!), hex) { error in
                XCTAssertEqual((error as? WireError)?.rawValue, expected, hex)
            }
        }
    }

    func testHKDFVectors() throws {
        let rows = try XCTUnwrap(v["hkdf"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            let ikm = try XCTUnwrap(Data(hexString: row["ikmHex"] as! String))
            let salt = try XCTUnwrap(Data(hexString: row["saltHex"] as! String))
            let info = row["info"] as! String
            let channel = try XCTUnwrap(Wire.Channel(rawValue: String(info.split(separator: "/").last!)))
            let key = SessionCrypto.sessionKey(k0: SymmetricKey(data: ikm),
                                               nonceM: salt.prefix(16), nonceD: salt.suffix(16), channel: channel)
            XCTAssertEqual(key.withUnsafeBytes { Data($0) }.hexString, row["okmHex"] as? String, info)
        }
    }

    func testKeyConstants() throws {
        XCTAssertEqual(SessionCrypto.unpairedKey.withUnsafeBytes { Data($0) }, FixtureStore.keyBytes(named: "unpaired"))
        let paired = try XCTUnwrap(FixtureStore.keyBytes(named: "paired"))
        XCTAssertEqual(SessionCrypto.handshakeKey(pairingSecret: paired).withUnsafeBytes { Data($0) }, paired)
        XCTAssertEqual(SessionCrypto.handshakeKey(pairingSecret: nil).withUnsafeBytes { Data($0) },
                       FixtureStore.keyBytes(named: "unpaired"))
    }

    func testRelayRoom() throws {
        let row = try XCTUnwrap(v["relayRoom"] as? [String: Any])
        let secret = try XCTUnwrap(Data(hexString: row["secretHex"] as! String))
        XCTAssertEqual(SessionCrypto.relayRoom(pairingSecret: secret), row["room"] as? String)
    }

    func testPairURIBuildAndParse() throws {
        let row = try XCTUnwrap(v["pairURI"] as? [String: Any])
        let expiresAt = try XCTUnwrap((row["expiresAt"] as? NSNumber)?.int64Value)
        let uri = PairingURI(macId: UUID(uuidString: row["macId"] as! String)!,
                             macName: row["macName"] as! String,
                             secret: Data(hexString: row["secretHex"] as! String)!,
                             expiresAt: expiresAt,
                             relay: URL(string: row["relay"] as! String))
        XCTAssertEqual(uri.uri, row["uri"] as? String)

        let before = Date(timeIntervalSince1970: TimeInterval(expiresAt - 60))
        XCTAssertEqual(try PairingURI.parse(row["uri"] as! String, now: before), uri)

        let after = Date(timeIntervalSince1970: TimeInterval(expiresAt + 1))
        XCTAssertThrowsError(try PairingURI.parse(row["uri"] as! String, now: after)) { error in
            XCTAssertEqual(error as? PairingURI.ParseError, .expired)
        }
        XCTAssertThrowsError(try PairingURI.parse("https://example.com", now: before))
    }

    func testMacVerify() {
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let data = Data("hello".utf8)
        let tag = SessionCrypto.mac(data, key: key)
        XCTAssertEqual(tag.count, SessionCrypto.hmacSize)
        XCTAssertTrue(SessionCrypto.verify(tag, for: data, key: key))
        var bad = tag
        bad[bad.count - 1] ^= 1
        XCTAssertFalse(SessionCrypto.verify(bad, for: data, key: key))
        XCTAssertEqual(SessionCrypto.makeNonce().count, 16)
        XCTAssertNotEqual(SessionCrypto.makePairingSecret(), SessionCrypto.makePairingSecret())
    }
}
