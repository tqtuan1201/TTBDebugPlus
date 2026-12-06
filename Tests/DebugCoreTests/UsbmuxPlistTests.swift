//
//  UsbmuxPlistTests.swift
//  DebugCoreTests — 2-TECH_DESIGN.md §2.2: usbmuxd header + plist messages (AC-34)
//

import XCTest
@testable import DebugCore

final class UsbmuxPlistTests: XCTestCase {
    func testHeaderIsLittleEndianWithTotalLength() throws {
        let data = Usbmux.listen(tag: 7)
        let header = try Usbmux.decodeHeader(data.prefix(16))
        XCTAssertEqual(Int(header.length), data.count)
        XCTAssertEqual(header.version, 1)
        XCTAssertEqual(header.message, 8)
        XCTAssertEqual(header.tag, 7)
        XCTAssertEqual(Array(data[4 ..< 8]), [1, 0, 0, 0], "version 1, little-endian")
        XCTAssertEqual(Array(data[8 ..< 12]), [8, 0, 0, 0], "plist message")

        let body = try XCTUnwrap(PropertyListSerialization.propertyList(from: data.dropFirst(16), format: nil) as? [String: Any])
        XCTAssertEqual(body["MessageType"] as? String, "Listen")
        XCTAssertEqual(body["ProgName"] as? String, "TTBDebugPlus")
    }

    func testConnectStoresPortInNetworkByteOrder() throws {
        let data = Usbmux.connect(deviceID: 5, port: 47810, tag: 2)
        let body = try XCTUnwrap(PropertyListSerialization.propertyList(from: data.dropFirst(16), format: nil) as? [String: Any])
        XCTAssertEqual(body["MessageType"] as? String, "Connect")
        XCTAssertEqual(body["DeviceID"] as? Int, 5)
        XCTAssertEqual(body["PortNumber"] as? Int, 0xC2BA, "47810 = 0xBAC2 → htons → 0xC2BA")
        XCTAssertEqual(Usbmux.hostPort(0xC2BA), 47810)
        XCTAssertEqual(Usbmux.networkPort(62078), 0x7EF2)
    }

    func testDecodesAttachedDetachedPairedAndResult() throws {
        let attached = Usbmux.reply(from: [
            "MessageType": "Attached", "DeviceID": 3,
            "Properties": ["ConnectionType": "USB", "DeviceID": 3, "SerialNumber": "00008101-000A", "ProductID": 4776, "LocationID": 1],
        ])
        XCTAssertEqual(attached, .attached(.init(id: 3, udid: "00008101-000A", connectionType: "USB", productId: 4776)))

        let network = Usbmux.reply(from: [
            "MessageType": "Attached", "DeviceID": 9,
            "Properties": ["ConnectionType": "Network", "SerialNumber": "X"],
        ])
        guard case .attached(let device) = network else { return XCTFail("\(network)") }
        XCTAssertFalse(device.isUSB)

        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Detached", "DeviceID": 3]), .detached(deviceID: 3))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Paired", "DeviceID": 3]), .paired(deviceID: 3))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Result", "Number": 0]), .result(.ok))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Result", "Number": 3]), .result(.connectionRefused))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Result", "Number": 2]), .result(.badDevice))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Result", "Number": 6]), .result(.badVersion))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Result", "Number": 42]), .result(.other(42)))
        XCTAssertEqual(Usbmux.reply(from: ["MessageType": "Attached"]), .unknown("Attached"), "no SerialNumber")
    }

    func testDecodesPairRecordAndDeviceList() {
        XCTAssertEqual(Usbmux.reply(from: ["PairRecordData": Data([1, 2])]), .pairRecord(Data([1, 2])))
        let list = Usbmux.reply(from: ["DeviceList": [
            ["MessageType": "Attached", "DeviceID": 1, "Properties": ["ConnectionType": "USB", "SerialNumber": "A"]],
            ["MessageType": "Attached", "DeviceID": 2, "Properties": ["ConnectionType": "Network", "SerialNumber": "B"]],
        ]])
        XCTAssertEqual(list, .deviceList([
            .init(id: 1, udid: "A", connectionType: "USB", productId: nil),
            .init(id: 2, udid: "B", connectionType: "Network", productId: nil),
        ]))
    }

    func testFrameReaderHandlesSplitAndCoalescedReads() throws {
        let a = Usbmux.encode(["MessageType": "Result", "Number": 0], tag: 1)
        let b = Usbmux.encode(["MessageType": "Detached", "DeviceID": 4], tag: 0)
        var stream = a + b
        var reader = Usbmux.FrameReader()
        var replies: [Usbmux.Reply] = []
        // One byte at a time, then the rest in one go.
        for _ in 0 ..< 20 { replies += try reader.append(Data([stream.removeFirst()])).map(\.1) }
        XCTAssertTrue(replies.isEmpty)
        replies += try reader.append(stream).map(\.1)
        XCTAssertEqual(replies, [.result(.ok), .detached(deviceID: 4)])
    }

    func testRejectsBadHeaders() {
        func header(_ words: [UInt32]) -> Data {
            words.reduce(into: Data()) { data, w in withUnsafeBytes(of: w.littleEndian) { data.append(contentsOf: $0) } }
        }
        XCTAssertThrowsError(try Usbmux.decodeHeader(header([16, 0, 8, 0]))) {
            XCTAssertEqual($0 as? Usbmux.DecodeError, .unsupportedVersion(0))
        }
        XCTAssertThrowsError(try Usbmux.decodeHeader(header([16, 1, 1, 0]))) {
            XCTAssertEqual($0 as? Usbmux.DecodeError, .unsupportedMessage(1))
        }
        XCTAssertThrowsError(try Usbmux.decodeHeader(header([8, 1, 8, 0])))
        XCTAssertThrowsError(try Usbmux.decodeHeader(header([UInt32(Usbmux.maxMessageSize + 1), 1, 8, 0])))
        XCTAssertThrowsError(try Usbmux.decodeBody(Data("not a plist".utf8)))
    }
}
