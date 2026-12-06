//
//  ConnectionViewModel.swift
//  TTBDebugPlus — D1/D2 (AC-29, AC-8, AC-27, AC-31): the one view model the connection chip,
//  device picker, Connection Health, the device menu and the pairing sheet read.
//
//  Reads `SessionController` (already throttled to ≤ 10 Hz) and turns snapshots into
//  `DevicePickerRow` / `ConnectionChipModel` / `HealthBanner` (pure, tested in DebugCoreTests).
//  Views never touch the transport (7-DESIGN-AUDIT §4).
//

import Combine
import Foundation
import Observation

@Observable
@MainActor
final class ConnectionViewModel {
    private(set) var rows: [DevicePickerRow] = []
    /// Full snapshots, for the details Connection Health shows (app, model, every path).
    private(set) var snapshots: [DeviceDirectory.Snapshot] = []
    /// USB devices attached but not trusted yet (EC-1).
    private(set) var untrustedUSBCount = 0
    /// The QR on screen; nil when the pairing sheet is closed (AC-27).
    private(set) var pairing: PairingSession?
    /// When each spinning row started spinning (AC-31).
    private(set) var connectingClock = ConnectingClock()
    /// The device the rest of the app shows. Set by the picker; a lone device is auto-picked.
    var selectedDeviceId: UUID? {
        didSet { if selectedDeviceId != oldValue { reselect() } }
    }

    @ObservationIgnored let controller: SessionController
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored private let now: () -> TimeInterval

    init(controller: SessionController, now: @escaping () -> TimeInterval = DeviceLink.uptime) {
        self.controller = controller
        self.now = now
        controller.$devices
            .sink { [weak self] in self?.apply($0) }
            .store(in: &cancellables)
        controller.$untrustedUSB
            .sink { [weak self] in self?.untrustedUSBCount = $0.count }
            .store(in: &cancellables)
        controller.$pairing
            .sink { [weak self] in self?.pairing = $0 }
            .store(in: &cancellables)
    }

    /// The selected row, nil when nothing is picked.
    var selectedRow: DevicePickerRow? {
        guard let selectedDeviceId else { return nil }
        return rows.first { $0.id == selectedDeviceId }
    }

    /// The toolbar chip; nil hides it (no device).
    var chip: ConnectionChipModel? { selectedRow?.chip }

    /// Connection Health banners, most urgent first (§3.4).
    var banners: [HealthBanner] { HealthBanner.make(rows: rows, untrustedUSB: untrustedUSBCount) }

    /// Every snapshot of one device (one per path it is seen on).
    func snapshots(of id: UUID) -> [DeviceDirectory.Snapshot] { snapshots.filter { $0.deviceId == id } }

    /// Seconds the row has spun; read inside a `TimelineView` so it ticks.
    func waited(_ id: UUID) -> TimeInterval? { connectingClock.waited(id, now: now()) }

    func start() { controller.start() }
    func stop() { controller.stop() }
    func pickerOpened() { controller.pickerOpened() }
    func retry(_ id: UUID) { controller.retry(id) }
    func forget(_ id: UUID) { controller.forget(id) }

    // MARK: Pairing sheet

    func startPairing() { controller.startPairing() }
    func refreshPairing() { controller.refreshPairing() }
    func cancelPairing() { controller.cancelPairing() }

    func select(shortcut: Int) {
        if let row = rows.first(where: { $0.shortcut == shortcut }) { selectedDeviceId = row.id }
    }

    private func apply(_ devices: [DeviceDirectory.Snapshot]) {
        snapshots = devices
        rows = DevicePickerModel.rows(devices, now: now())
        connectingClock.update(rows, now: now())
        reselect()
    }

    private func reselect() {
        let next = DevicePickerModel.selection(current: selectedDeviceId, rows: rows)
        if next != selectedDeviceId { selectedDeviceId = next }
    }
}
