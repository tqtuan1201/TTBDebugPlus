//
//  UsbmuxPlist.swift
//  DebugCore — 2-TECH_DESIGN.md §2.2: usbmuxd message format (pure, no I/O)
//
//  Every message is a 16-byte little-endian header followed by an XML plist:
//  { length (header + body), version = 1, message = 8 (plist), tag }.
//

import Foundation

enum Usbmux {
    static let headerSize = 16
    static let protocolVersion: UInt32 = 1
    static let plistMessage: UInt32 = 8
    /// Any real usbmuxd message is a few KB (a pair record is the largest); anything
    /// bigger means the stream is out of sync.
    static let maxMessageSize = 1 << 20

    static let progName = "TTBDebugPlus"
    static let clientVersion = "TTBDebugPlus-3"

    struct Header: Equatable, Sendable {
        var length: UInt32
        var version: UInt32
        var message: UInt32
        var tag: UInt32
    }

    enum ResultCode: Equatable, Sendable {
        case ok
        case badCommand
        case badDevice
        case connectionRefused
        case badVersion
        case other(Int)

        init(_ number: Int) {
            switch number {
            case 0: self = .ok
            case 1: self = .badCommand
            case 2: self = .badDevice
            case 3: self = .connectionRefused
            case 6: self = .badVersion
            default: self = .other(number)
            }
        }
    }

    struct Device: Equatable, Hashable, Sendable {
        var id: Int
        /// The device UDID (`SerialNumber`), also the pair record id.
        var udid: String
        var connectionType: String
        var productId: Int?

        var isUSB: Bool { connectionType == "USB" }
    }

    enum Reply: Equatable, Sendable {
        case result(ResultCode)
        case attached(Device)
        case detached(deviceID: Int)
        case paired(deviceID: Int)
        case pairRecord(Data)
        case deviceList([Device])
        case unknown(String?)
    }

    enum DecodeError: Error, Equatable {
        case unsupportedVersion(UInt32)
        case unsupportedMessage(UInt32)
        case badLength(UInt32)
        case badPlist
    }

    // MARK: Requests

    static func listen(tag: UInt32) -> Data {
        request("Listen", tag: tag)
    }

    static func connect(deviceID: Int, port: UInt16, tag: UInt32) -> Data {
        request("Connect", tag: tag, extra: ["DeviceID": deviceID, "PortNumber": networkPort(port)])
    }

    static func readPairRecord(udid: String, tag: UInt32) -> Data {
        request("ReadPairRecord", tag: tag, extra: ["PairRecordID": udid])
    }

    static func listDevices(tag: UInt32) -> Data {
        request("ListDevices", tag: tag)
    }

    /// usbmuxd wants `htons(port)` stored as a plain integer.
    static func networkPort(_ port: UInt16) -> Int { Int(port.bigEndian) }

    static func hostPort(_ networkValue: Int) -> UInt16 { UInt16(truncatingIfNeeded: networkValue).bigEndian }

    static func request(_ type: String, tag: UInt32, extra: [String: Any] = [:]) -> Data {
        var dict: [String: Any] = [
            "MessageType": type,
            "ProgName": progName,
            "ClientVersionString": clientVersion,
            "kLibUSBMuxVersion": 3,
        ]
        for (key, value) in extra { dict[key] = value }
        return encode(dict, tag: tag)
    }

    static func encode(_ dict: [String: Any], tag: UInt32) -> Data {
        // A [String: property-list value] dictionary always serializes.
        let body = (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
        var data = Data(capacity: headerSize + body.count)
        for word in [UInt32(headerSize + body.count), protocolVersion, plistMessage, tag] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(body)
        return data
    }

    // MARK: Replies

    static func decodeHeader(_ bytes: Data) throws -> Header {
        precondition(bytes.count >= headerSize)
        func word(_ i: Int) -> UInt32 {
            let base = bytes.startIndex + i * 4
            return (0 ..< 4).reduce(UInt32(0)) { $0 | UInt32(bytes[base + $1]) << (8 * UInt32($1)) }
        }
        let header = Header(length: word(0), version: word(1), message: word(2), tag: word(3))
        guard header.length >= UInt32(headerSize), header.length <= UInt32(maxMessageSize) else {
            throw DecodeError.badLength(header.length)
        }
        guard header.version == protocolVersion else { throw DecodeError.unsupportedVersion(header.version) }
        guard header.message == plistMessage else { throw DecodeError.unsupportedMessage(header.message) }
        return header
    }

    static func decodeBody(_ body: Data) throws -> Reply {
        guard let dict = try? PropertyListSerialization.propertyList(from: body, options: [], format: nil) as? [String: Any] else {
            throw DecodeError.badPlist
        }
        return reply(from: dict)
    }

    static func reply(from dict: [String: Any]) -> Reply {
        let type = dict["MessageType"] as? String
        switch type {
        case "Result":
            return .result(ResultCode((dict["Number"] as? Int) ?? -1))
        case "Attached":
            guard let device = device(from: dict) else { return .unknown(type) }
            return .attached(device)
        case "Detached":
            guard let id = dict["DeviceID"] as? Int else { return .unknown(type) }
            return .detached(deviceID: id)
        case "Paired":
            guard let id = dict["DeviceID"] as? Int else { return .unknown(type) }
            return .paired(deviceID: id)
        default:
            // ReadPairRecord and ListDevices replies carry no MessageType.
            if let record = dict["PairRecordData"] as? Data { return .pairRecord(record) }
            if let list = dict["DeviceList"] as? [[String: Any]] { return .deviceList(list.compactMap(device(from:))) }
            return .unknown(type)
        }
    }

    private static func device(from dict: [String: Any]) -> Device? {
        let props = dict["Properties"] as? [String: Any] ?? [:]
        guard let id = (dict["DeviceID"] as? Int) ?? (props["DeviceID"] as? Int),
              let udid = props["SerialNumber"] as? String else { return nil }
        return Device(id: id, udid: udid,
                      connectionType: props["ConnectionType"] as? String ?? "",
                      productId: props["ProductID"] as? Int)
    }

    /// Splits a byte stream into messages: partial reads wait, several messages in one read all come out.
    struct FrameReader {
        private var buffer = Data()

        mutating func append(_ bytes: Data) throws -> [(Header, Reply)] {
            buffer.append(bytes)
            var out: [(Header, Reply)] = []
            while buffer.count >= headerSize {
                let header = try decodeHeader(buffer.prefix(headerSize))
                let length = Int(header.length)
                guard buffer.count >= length else { break }
                let body = buffer.subdata(in: buffer.startIndex + headerSize ..< buffer.startIndex + length)
                buffer.removeFirst(length)
                out.append((header, try decodeBody(body)))
            }
            return out
        }
    }
}
