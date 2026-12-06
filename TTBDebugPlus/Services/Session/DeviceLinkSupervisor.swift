//
//  DeviceLinkSupervisor.swift
//  DebugCore — 2-TECH_DESIGN.md §5, PROTOCOL.md §7: one device, kept connected
//
//  Supervises `DeviceLink`s for one device on one path:
//
//  - Dials, and re-dials after a drop with backoff 0, 0.5, 1, 2, 4, 8 s (then every 8 s)
//    for `reconnectWindow` (30 s). Past it the device is Disconnected with a reason (AC-14).
//  - `bye{suspended}` = the app went to the background on purpose: Background, not
//    Reconnecting; it re-dials every `suspendedRetry` with no cutoff.
//  - A fatal `bye` (stopped, pairRequired, clockSkew, badHmac, protoMismatch) stops re-dialling.
//  - `keepDialingAfterWindow` (USB): past the window the device shows Disconnected but the
//    supervisor still dials every few seconds, so an app relaunched from Xcode or the home
//    screen is found without any usbmux event (F1 soak).
//  - A refused dial (nothing listens on the app ports any more) means the app exited,
//    whatever the drop looked like (F1 soak: a killed app showed "No response").
//  - Hands its `ResumeTracker` from one link to the next, so `resume` picks up where the
//    last link stopped (AC-13) and records replayed from a previous session keep their
//    origin session id, with no duplicates (AC-16, EC-12).
//  - Evaluates `LivenessEvaluator` every `livenessInterval` and on every link event;
//    emits only when the state really changes (AC-11, AC-12, AC-15).
//  - Dials through an async `Dial` (USB: usbmux Connect → `UsbBridge` → loopback WSLink).
//  - Stale secret on USB/Sim (the device forgot this Mac): `bye{badHmac}` before live →
//    one more dial unsigned, so the device answers `needsPair` and pairing replaces it (§6.4).
//
//  Everything runs on `queue`.
//

import Foundation

final class DeviceLinkSupervisor: @unchecked Sendable {
    struct Config: Sendable {
        var macId: UUID
        var macName: String
        var link: WireLink
        var channel: Wire.Channel = .control
        /// Delay before re-dial n (the last one repeats).
        var backoff: [TimeInterval] = [0, 0.5, 1, 2, 4, 8]
        var reconnectWindow: TimeInterval = LivenessEvaluator.reconnectWindow
        var suspendedRetry: TimeInterval = 5
        /// Past `reconnectWindow`: nil = stop dialling; else dial again every this many seconds
        /// while showing Disconnected (cheap local paths: USB).
        var keepDialingAfterWindow: TimeInterval?
        var livenessInterval: TimeInterval = 1
        var handshakeTimeout: TimeInterval = 5
        var allowInBandPairing = true
    }

    enum Event: Sendable {
        case liveness(LivenessState)
        case connected(Wire.HelloAck)
        /// The device runs a session we have not seen on this `DeviceLinkSupervisor` (first connect,
        /// or the app restarted). `prev` is the device's previous session, if it still has one.
        case sessionStarted(previous: UUID?, current: UUID, devicePrev: UUID?)
        case record(DeviceLink.Record)
        case message(WireMessage)
        case paired(deviceId: UUID, secret: Data)
        case linkClosed(DeviceLink.CloseCause)
    }

    /// A transport ready to `start()`, plus what must stay alive with it (a `UsbBridge`).
    struct Dialed {
        var transport: WSLink
        /// Called once when the link on this transport closed (close the bridge…).
        var release: (() -> Void)?

        init(transport: WSLink, release: (() -> Void)? = nil) {
            self.transport = transport
            self.release = release
        }
    }

    /// Opens a path to the device; the result may arrive on any queue. nil = the path failed.
    /// The transport must run on the given queue.
    typealias Dial = (DispatchQueue, @escaping (Dialed?) -> Void) -> Void

    var onEvent: ((Event) -> Void)?

    let config: Config
    let queue: DispatchQueue
    private let pairingSecret: () -> Data?
    private let dial: Dial
    private let resumeSeed: (() -> [UUID: UInt64])?
    private let clock: () -> TimeInterval

    private var running = false
    /// `stop()` ran. Not the same as `!running`: `start()` hops to `queue`, so a supervisor
    /// the directory has just started is not running yet but is not finished either (F2
    /// matrix #8: a Simulator relaunch flashed "Disconnected" for that one hop).
    private var stopped = false
    private var link: DeviceLink?
    private var dialing = 0
    private var release: (() -> Void)?
    private var linkWentLive = false
    private var linkUsedSecret = false
    private var skipStoredSecret = false
    private var retriedUnsigned = false
    private var hint: DisconnectReason?
    private var tracker: ResumeTracker
    private var currentSessionId: UUID?
    private var everConnected = false
    private var attempt = 0
    private var failedAt: TimeInterval?
    private var failureReason: DisconnectReason?
    private var terminalBye: Wire.Bye.Reason?
    private var suspendedSince: TimeInterval?
    private var gaveUp = false
    private var retryWork: DispatchWorkItem?
    private var livenessTimer: DispatchSourceTimer?
    private var lastEmitted: LivenessState?

    private let lock = NSLock()
    private var _liveness: LivenessState?

    /// - Parameter resumeSeed: read before every dial; merged into the tracker so a link opened
    ///   after another path delivered records resumes from there (`DeviceDirectory`).
    init(config: Config, queue: DispatchQueue = DispatchQueue(label: "ttb.device-link-supervisor"),
         pairingSecret: @escaping () -> Data?, dial: @escaping Dial,
         tracker: ResumeTracker = ResumeTracker(), resumeSeed: (() -> [UUID: UInt64])? = nil,
         clock: @escaping () -> TimeInterval = DeviceLink.uptime) {
        self.config = config
        self.queue = queue
        self.pairingSecret = pairingSecret
        self.dial = dial
        self.tracker = tracker
        self.resumeSeed = resumeSeed
        self.clock = clock
    }

    convenience init(config: Config, queue: DispatchQueue = DispatchQueue(label: "ttb.device-link-supervisor"),
                     pairingSecret: @escaping () -> Data?, makeTransport: @escaping (DispatchQueue) -> WSLink,
                     tracker: ResumeTracker = ResumeTracker(), clock: @escaping () -> TimeInterval = DeviceLink.uptime) {
        self.init(config: config, queue: queue, pairingSecret: pairingSecret,
                  dial: { q, done in done(Dialed(transport: makeTransport(q))) }, tracker: tracker, clock: clock)
    }

    /// Last evaluated state; nil until the first connection (or until giving up on it).
    var liveness: LivenessState? { lock.withLock { _liveness } }

    /// Resume state (call on `queue`; the live link holds the newest copy).
    var resumeTracker: ResumeTracker { link?.tracker ?? tracker }

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.stopped = false
            self.startLivenessTimer()
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.stopped = true
            self.retryWork?.cancel()
            self.retryWork = nil
            self.livenessTimer?.cancel()
            self.livenessTimer = nil
            self.link?.cancel()
            // The link's `.closed` event may come after this supervisor is gone: free the
            // path (e.g. the USB bridge) now instead of relying on it.
            self.release?()
            self.release = nil
        }
    }

    /// The next transport failure is blamed on `reason` (e.g. `.macAsleep` before sleep).
    func setFailureHint(_ reason: DisconnectReason?) {
        queue.async { self.hint = reason }
    }

    /// Dial now instead of waiting for the backoff (Mac woke up, a path came back).
    /// Also lifts a "gave up" state; a fatal `bye` still needs `stop()` + `start()`.
    func redialNow() {
        queue.async {
            guard self.running, self.link == nil, self.dialing == 0, self.terminalBye == nil else { return }
            self.retryWork?.cancel()
            self.retryWork = nil
            self.attempt = 0
            if self.gaveUp {
                self.gaveUp = false
                self.failedAt = self.clock()
            }
            if self.livenessTimer == nil { self.startLivenessTimer() }
            self.connect()
        }
    }

    /// Call on `queue`: a link is live on this path.
    var isConnected: Bool { link?.phase == .live }

    /// Call on `queue`: this supervisor will not dial again by itself.
    var isFinished: Bool { stopped || (gaveUp && config.keepDialingAfterWindow == nil) || terminalBye != nil }

    /// Past the window but still dialling (`keepDialingAfterWindow`).
    private var mayDial: Bool { running && terminalBye == nil && (!gaveUp || config.keepDialingAfterWindow != nil) }

    /// Sends on the live link (call on `queue`). False when not live.
    @discardableResult
    func send(_ type: WireType, body: Data) -> Bool {
        link?.send(type, body: body) ?? false
    }

    // MARK: Dialling

    private func connect() {
        retryWork = nil
        guard mayDial, link == nil, dialing == 0 else { return }
        dialing += 1
        dial(queue) { [weak self] dialed in
            guard let self else { dialed?.release?(); return }
            self.queue.async { self.dialed(dialed) }
        }
    }

    private func dialed(_ dialed: Dialed?) {
        dialing -= 1
        guard mayDial, link == nil else {
            dialed?.transport.cancel()
            dialed?.release?()
            return
        }
        guard let dialed else {
            // In the background the app has closed its listener, so USB dials are refused
            // until it is back in the foreground: keep retrying quietly, never give up (seen
            // in the F1 soak: the Mac gave up after 30 s and stayed "App in background").
            if suspendedSince != nil {
                scheduleRetry(after: config.suspendedRetry)
                evaluateLiveness()
                return
            }
            // A refused dial: the device is there but nothing listens on the app ports, so the
            // app exited — whatever the drop looked like (a killed app often goes silent and
            // drops as "No response"; F1 soak). A Mac-side hint (asleep) still wins.
            transportFailed(hint: .appExited)
            evaluateLiveness()
            return
        }
        if let seed = resumeSeed?() {
            tracker = ResumeTracker(lastSeq: tracker.lastSeq.merging(seed) { max($0, $1) })
        }
        let secret = skipStoredSecret ? nil : pairingSecret()
        linkUsedSecret = secret != nil
        linkWentLive = false
        let cfg = DeviceLink.Config(link: config.link, channel: config.channel, macId: config.macId,
                                    macName: config.macName, pairingSecret: secret, sessionId: nil,
                                    handshakeTimeout: config.handshakeTimeout,
                                    allowInBandPairing: config.allowInBandPairing)
        let l = DeviceLink(transport: dialed.transport, config: cfg, tracker: tracker, clock: clock)
        l.onEvent = { [weak self, weak l] event in
            guard let self, let l else { return }
            self.handle(event, from: l)
        }
        link = l
        release = dialed.release
        l.start()
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard mayDial else { return }
        let delay = gaveUp ? (config.keepDialingAfterWindow ?? delay) : delay
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func nextBackoff() -> TimeInterval {
        let delays = config.backoff.isEmpty ? [1] : config.backoff
        defer { attempt += 1 }
        return delays[min(attempt, delays.count - 1)]
    }

    // MARK: Link events

    private func handle(_ event: DeviceLink.Event, from l: DeviceLink) {
        guard l === link else { return } // an old link
        switch event {
        case .connected(let ack):
            everConnected = true
            gaveUp = false
            linkWentLive = true
            attempt = 0
            failedAt = nil
            failureReason = nil
            hint = nil
            suspendedSince = nil
            skipStoredSecret = false
            retriedUnsigned = false
            if ack.sessionId != currentSessionId {
                let previous = currentSessionId
                currentSessionId = ack.sessionId
                onEvent?(.sessionStarted(previous: previous, current: ack.sessionId, devicePrev: ack.prevSessionId))
            }
            onEvent?(.connected(ack))
            evaluateLiveness()
        case .paired(let deviceId, let secret):
            skipStoredSecret = false
            onEvent?(.paired(deviceId: deviceId, secret: secret))
        case .record(let r):
            onEvent?(.record(r))
        case .message(let m):
            onEvent?(.message(m))
        case .heartbeat, .appState:
            evaluateLiveness()
        case .closed(let cause):
            tracker = l.tracker
            tracker.settleChunkHold() // a record cut mid-chunk is asked for again (LOW #9)
            // A suspended app went to the background before it said bye: count from then.
            if case .byeReceived(.suspended) = cause, suspendedSince == nil {
                suspendedSince = l.signals.backgroundSince
            }
            link = nil
            release?()
            release = nil
            onEvent?(.linkClosed(cause))
            linkClosed(cause)
            evaluateLiveness()
        }
    }

    private func linkClosed(_ cause: DeviceLink.CloseCause) {
        switch cause {
        case .cancelled:
            return // stop() or giving up
        case .byeReceived(.suspended):
            if suspendedSince == nil { suspendedSince = clock() }
            failedAt = nil
            scheduleRetry(after: config.suspendedRetry)
        case .byeReceived(.badHmac) where staleSecretSuspected:
            // §6.2/§6.4: the device no longer knows this Mac (reinstalled, unpaired) and signed
            // `bye` with UNPAIRED_KEY. Dial once unsigned; it answers `needsPair` on USB/Sim.
            retriedUnsigned = true
            skipStoredSecret = true
            scheduleRetry(after: 0)
        case .byeReceived(let reason) where reason.isFatal:
            terminalBye = reason
        case .byeSent(let reason):
            terminalBye = reason
        case .pairingFailed:
            terminalBye = .pairRequired
        case .byeReceived, .transport, .handshakeTimeout, .protocolError:
            if suspendedSince != nil { return scheduleRetry(after: config.suspendedRetry) }
            transportFailed(hint: cause.disconnectHint)
        }
    }

    private var staleSecretSuspected: Bool {
        !linkWentLive && linkUsedSecret && !retriedUnsigned && config.allowInBandPairing
            && config.link.allowsInBandPairing && config.channel == .control
    }

    private func transportFailed(hint linkHint: DisconnectReason?) {
        if failedAt == nil { failedAt = clock() }
        if let reason = hint ?? linkHint { failureReason = reason }
        scheduleRetry(after: nextBackoff())
    }

    // MARK: Liveness

    private func startLivenessTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + config.livenessInterval, repeating: config.livenessInterval,
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.evaluateLiveness() }
        timer.resume()
        livenessTimer = timer
    }

    private func evaluateLiveness() {
        guard running else { return }
        let now = clock()
        if let failedAt, !gaveUp, now - failedAt > config.reconnectWindow {
            gaveUp = true
            if config.keepDialingAfterWindow == nil {
                retryWork?.cancel()
                retryWork = nil
                link?.cancel()
            }
        }
        guard let input = livenessInput(now: now) else { return }
        let state = LivenessEvaluator.evaluate(input)
        lock.withLock { _liveness = state }
        if lastEmitted.map(Self.significant) != Self.significant(state) {
            lastEmitted = state
            onEvent?(.liveness(state))
        }
        // Review 2026-12-06 (AC-33 idle CPU): a finished supervisor has nothing left to watch.
        // `redialNow()` / `start()` restart the timer.
        if isFinished, link == nil {
            livenessTimer?.cancel()
            livenessTimer = nil
        }
    }

    /// The live link's signals, or nil when no link is live. Call on `queue` (diagnostics).
    var linkSignals: DeviceLink.Signals? {
        guard let l = link, l.phase == .live else { return nil }
        return l.signals
    }

    private func livenessInput(now: TimeInterval) -> LivenessInput? {
        var i = LivenessInput()
        i.link = config.link
        if let terminalBye {
            i.lastBye = terminalBye
        } else if let since = suspendedSince {
            i.lastBye = .suspended
            i.backgroundSince = since
        } else if let failedAt {
            guard everConnected || gaveUp else { return nil }
            i.transportFailed = true
            i.reconnectElapsed = gaveUp ? .greatestFiniteMagnitude : now - failedAt
            i.failureReason = failureReason
        } else if let l = link, l.phase == .live {
            let s = l.signals
            i.pongAge = s.pongAge
            i.heartbeatAge = s.heartbeatAge
            i.mainLagMs = s.mainLagMs
            i.appState = s.appState
            i.backgroundSince = s.backgroundSince
        } else {
            return nil // dialling / handshaking with nothing to report yet
        }
        return i
    }

    /// What a UI cares about: the kind, plus the hang lag, the disconnect reason and the link.
    private static func significant(_ s: LivenessState) -> String {
        switch s {
        case .live(let link): return "live:\(link?.rawValue ?? "-")"
        case .hang(let lag): return "hang:\(lag)"
        case .disconnected(let reason): return "disconnected:\(reason)"
        default: return s.kind.rawValue
        }
    }
}
