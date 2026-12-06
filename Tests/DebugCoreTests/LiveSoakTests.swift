//
//  LiveSoakTests.swift
//  DebugCoreTests — F1 (5-TEST_PLAN §2, PRD G1/G2): the Mac side of the real-device soak.
//
//  Opt-in, needs an iPhone on USB running the Example app launched with `TTB_SOAK_TICK=1`
//  (it logs "soak tick #n" 10 times a second):
//
//      TTB_SOAK_LIVE=1 TTB_SOAK_SECONDS=1860 TTB_SOAK_OUT=/path/soak.log \
//          swift test --filter LiveSoakTests
//
//  Runs the same `SessionController` the app runs (USB discovery, auto-pairing, liveness)
//  and writes one line per liveness change and per new app session, plus a summary every
//  30 s: ticks received, duplicates, gaps. The external script stops the process at a
//  breakpoint, kills it, etc.; this test only watches and counts.
//

import Combine
import Foundation
import XCTest
@testable import DebugCore

final class LiveSoakTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        let lock = NSLock()
        var ticks: [UUID: Set<Int>] = [:]
        var duplicates = 0
        var records = 0
        var sessionsStarted = 0
        var types: [String: Int] = [:]
        var samples = 0
        var closed = false
        // F3: flood count, link signals, RAM.
        var flood: [UUID: Set<Int>] = [:]
        var rtts: [Double] = []
        var rttOver100 = 0
        var maxHeartbeatAge = 0.0
        var maxPongAge = 0.0
        var memMin = Int.max
        var memMax = 0
        var shotSent: [UUID: Date] = [:]
        var shotLatency: [Double] = []
        var shotBytes: [Int] = []
    }

    @MainActor
    func testLiveSoak() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["TTB_SOAK_LIVE"] == "1", "set TTB_SOAK_LIVE=1")
        let seconds = TimeInterval(env["TTB_SOAK_SECONDS"] ?? "") ?? 120
        let outURL = URL(fileURLWithPath: env["TTB_SOAK_OUT"] ?? NSTemporaryDirectory() + "ttb-soak.log")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        defer { try? out.close() }
        let t0 = Date()
        let counter = Counter()
        func write(_ line: String) {
            counter.lock.lock(); defer { counter.lock.unlock() }
            guard !counter.closed else { return }
            let stamp = String(format: "%8.2f", Date().timeIntervalSince(t0))
            let iso = ISO8601DateFormatter().string(from: Date())
            out.write(Data("\(iso) +\(stamp)s \(line)\n".utf8))
        }

        let controller = SessionController(store: InMemoryPairingStore(), macName: "F1 Soak Mac")
        controller.onSessionStarted = { deviceId, ack, path in
            counter.lock.withLock { counter.sessionsStarted += 1 }  // write() takes the lock itself
            write("SESSION device=\(deviceId.uuidString.prefix(8)) session=\(ack.sessionId.uuidString.prefix(8)) path=\(path.map { "\($0)" } ?? "nil") app=\(ack.appInfo.bundleId)")
        }
        controller.onRecord = { _, record in
            let sample: String? = counter.lock.withLock {
                counter.records += 1
                counter.types["\(record.type)", default: 0] += 1
                guard counter.samples < 5 else { return nil }
                counter.samples += 1
                return String(decoding: record.body.prefix(160), as: UTF8.self)
            }
            if let sample { write("SAMPLE type=\(record.type) seq=\(record.seq) replay=\(record.isReplay) \(sample)") }
            if record.type == .perfMetrics, !record.isReplay, let m = try? Wire.decode(Wire.PerfMetrics.self, from: record.body) {
                write(String(format: "PERF cpu=%.1f%% mem=%dMB threads=%d fps=%@", m.cpu, m.memMB, m.threads, m.fps.map { "\($0)" } ?? "-"))
                counter.lock.withLock {
                    counter.memMin = min(counter.memMin, m.memMB)
                    counter.memMax = max(counter.memMax, m.memMB)
                }
            }
            if record.type == .apiLog, let a = try? Wire.decode(Wire.APILog.self, from: record.body) {
                write("API url=\(a.url) status=\(a.status.map(String.init) ?? "-") truncated=\(a.truncated) fullSize=\(a.fullSize.map(String.init) ?? "-") resBody=\(a.resBody?.count ?? 0) recordBytes=\(record.body.count) replay=\(record.isReplay)")
            }
            guard record.type == .consoleLog, let batch = Wire.ConsoleRecord.batch(from: record.body) else { return }
            let ticks = batch.compactMap { c -> Int? in
                guard c.message.hasPrefix("soak tick #") else { return nil }
                return Int(c.message.dropFirst("soak tick #".count))
            }
            let floods = batch.compactMap { c -> Int? in
                guard c.message.hasPrefix("soak flood #") else { return nil }
                return Int(c.message.dropFirst("soak flood #".count))
            }
            counter.lock.withLock {
                for n in ticks where counter.ticks[record.sessionId, default: []].insert(n).inserted == false {
                    counter.duplicates += 1
                }
                for n in floods where counter.flood[record.sessionId, default: []].insert(n).inserted == false {
                    counter.duplicates += 1
                }
            }
        }

        // F3 (AC-22): `TTB_SOAK_SHOTS=<delay s>,<count>` asks for full-size screenshots on the
        // media link, one every 0.5 s, while the RTT sampler watches the control link.
        controller.onMessage = { _, m in
            guard m.type == .screenshotChunk, m.body.count >= 20 else { return }
            let id = m.body.prefix(16).withUnsafeBytes { raw -> UUID in
                var u = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                withUnsafeMutableBytes(of: &u) { $0.copyMemory(from: raw) }
                return UUID(uuid: u)
            }
            let w = Int(m.body[16]) << 8 | Int(m.body[17]), h = Int(m.body[18]) << 8 | Int(m.body[19])
            let ms: Double? = counter.lock.withLock {
                guard let sent = counter.shotSent.removeValue(forKey: id) else { return nil }
                let ms = Date().timeIntervalSince(sent) * 1000
                counter.shotLatency.append(ms)
                counter.shotBytes.append(m.body.count)
                return ms
            }
            write(String(format: "SHOT %dx%d bytes=%d latency=%@", w, h, m.body.count, ms.map { String(format: "%.0fms", $0) } ?? "unmatched"))
        }
        var shotPlan: (at: Date, left: Int)?
        if let spec = env["TTB_SOAK_SHOTS"]?.split(separator: ","), spec.count == 2,
           let d = Double(spec[0]), let n = Int(spec[1]) { shotPlan = (t0.addingTimeInterval(d), n) }

        var lastKind: [UUID: String] = [:]
        let sub = controller.$devices.sink { rows in
            for row in rows {
                let kind = row.liveness.map { Self.describe($0) } ?? "dialing"
                let short = row.liveness?.kind.rawValue ?? "dialing"
                if lastKind[row.deviceId] != short {
                    lastKind[row.deviceId] = short
                    write("STATE device=\(row.deviceId.uuidString.prefix(8)) \(kind) path=\(row.activePath.map { "\($0)" } ?? "nil")")
                }
            }
        }
        defer { sub.cancel() }

        func summary(_ tag: String) {
            let lines: [String] = counter.lock.withLock {
                var lines = counter.ticks.map { sid, set -> String in
                    let maxN = set.max() ?? 0, minN = set.min() ?? 0
                    return "\(tag) session=\(sid.uuidString.prefix(8)) received=\(set.count) min=\(minN) max=\(maxN) gaps=\(maxN - minN + 1 - set.count)"
                }
                for (sid, set) in counter.flood {
                    let maxN = set.max() ?? 0, minN = set.min() ?? 0
                    lines.append("\(tag) FLOOD session=\(sid.uuidString.prefix(8)) received=\(set.count) min=\(minN) max=\(maxN) gaps=\(maxN - minN + 1 - set.count)")
                }
                let r = counter.rtts.sorted()
                if !r.isEmpty {
                    let p99 = r[min(r.count - 1, Int(Double(r.count) * 0.99))]
                    lines.append(String(format: "%@ LINK rttSamples=%d rttMedian=%.1fms rttP99=%.1fms rttMax=%.1fms rtt>=100ms=%d maxHeartbeatAge=%.2fs maxPongAge=%.2fs mem=%@..%dMB",
                                        tag, r.count, r[r.count / 2] * 1000, p99 * 1000, r.last! * 1000, counter.rttOver100,
                                        counter.maxHeartbeatAge, counter.maxPongAge,
                                        counter.memMin == .max ? "-" : "\(counter.memMin)", counter.memMax))
                }
                let types = counter.types.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                if !counter.shotLatency.isEmpty {
                    let l = counter.shotLatency.sorted()
                    lines.append(String(format: "%@ SHOTS received=%d pending=%d latencyMedian=%.0fms latencyMax=%.0fms bytesMax=%d",
                                        tag, l.count, counter.shotSent.count, l[l.count / 2], l.last!, counter.shotBytes.max() ?? 0))
                }
                lines.append("\(tag) records=\(counter.records) duplicates=\(counter.duplicates) sessionsStarted=\(counter.sessionsStarted) types[\(types)]")
                return lines
            }
            lines.forEach(write)
        }

        write("START seconds=\(Int(seconds))")
        controller.start()
        var nextSummary = Date().addingTimeInterval(30)
        var lastSlowRtt: Double?
        while Date().timeIntervalSince(t0) < seconds {
            try await Task.sleep(nanoseconds: 200_000_000)
            if let plan = shotPlan, Date() >= plan.at, let dev = controller.devices.first?.deviceId {
                let id = UUID()
                let body = try Wire.encode(Wire.ScreenshotRequest(id: id, quality: 1.0, scale: 1.0))
                counter.lock.withLock { counter.shotSent[id] = Date() }
                controller.sendMedia(.screenshotRequest, body: body, to: dev)
                shotPlan = plan.left > 1 ? (Date().addingTimeInterval(0.5), plan.left - 1) : nil
            }
            // F3: sample the live link (RTT of the last ping, heartbeat age, pong age).
            for row in controller.devices {
                guard let sig = controller.directory.linkSignals(of: row.deviceId) else { continue }
                // One line per slow ping (the same RTT stays until the next pong).
                if let rtt = sig.rtt, rtt >= 0.1, rtt != lastSlowRtt {
                    lastSlowRtt = rtt
                    write(String(format: "RTTSPIKE %.1fms heartbeatAge=%.2fs pongAge=%.2fs", rtt * 1000, sig.heartbeatAge, sig.pongAge))
                }
                counter.lock.withLock {
                    if let rtt = sig.rtt {
                        counter.rtts.append(rtt)
                        if rtt >= 0.1 { counter.rttOver100 += 1 }
                    }
                    counter.maxHeartbeatAge = max(counter.maxHeartbeatAge, sig.heartbeatAge)
                    counter.maxPongAge = max(counter.maxPongAge, sig.pongAge)
                }
            }
            if Date() >= nextSummary {
                summary("SUMMARY")
                nextSummary = Date().addingTimeInterval(30)
            }
        }
        summary("FINAL")
        controller.stop()
        try await Task.sleep(nanoseconds: 500_000_000)
        counter.lock.withLock { counter.closed = true }
    }

    private static func describe(_ s: LivenessState) -> String {
        switch s {
        case .live: return "live"
        case .background: return "background"
        case .hang(let lag): return "hang(\(lag)ms)"
        case .paused(let t): return String(format: "paused(%.1fs)", t)
        case .reconnecting(let t): return String(format: "reconnecting(%.1fs)", t)
        case .disconnected(let r): return "disconnected(\(r))"
        }
    }
}
