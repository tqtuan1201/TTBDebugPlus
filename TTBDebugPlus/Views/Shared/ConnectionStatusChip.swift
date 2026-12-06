//
//  ConnectionStatusChip.swift
//  TTBDebugPlus — D1 (AC-29, 7-DESIGN-AUDIT §3.1): state + path + reason in the toolbar.
//
//  Wraps `TTStatusPill` (no new pill) and `ChannelChip` for the path. Everything it shows
//  comes from `ConnectionChipModel`; hidden when no device is picked.
//

import SwiftUI

struct ConnectionStatusChip: View {
    let model: ConnectionChipModel
    var onOpenHealth: (() -> Void)? = nil
    /// AC-31: seconds the selected device has spun (nil when it does not) and the path to word
    /// the hint for. Only read while the chip spins, inside a 1 s timeline.
    var waited: (() -> TimeInterval?)? = nil
    var hintPath: TransportPath? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let maxWidth: CGFloat = 260
    static let minHitHeight: CGFloat = 24

    var body: some View {
        // Background counts up while nothing arrives from the (suspended) app: redraw only
        // when the text changes (1 s under a minute, then 1 min); no clock in any other state.
        if let since = model.countsFrom {
            TimelineView(CountSchedule(since: since)) { _ in
                chip(model.at(now: DeviceLink.uptime()))
            }
        } else if let waited, ConnectingClock.spins(model) {
            // AC-31: after 30 s of spinning the chip says why; the clock runs only while it spins.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                chip(model.stalled(path: hintPath ?? model.path, waited: waited()))
            }
        } else {
            chip(model)
        }
    }

    private func chip(_ model: ConnectionChipModel) -> some View {
        Button {
            onOpenHealth?()
        } label: {
            HStack(spacing: TTSpacing.xxs) {
                pill(model)
                if let path = model.path {
                    ChannelChip(channel: ConnectionChannel(path: path), style: .compact)
                        .accessibilityHidden(true) // spoken in the chip's value
                }
            }
            .frame(minHeight: Self.minHitHeight)
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : TTAnimation.normal, value: model.kind)
        .help(model.reason.map { "\($0) — click for Connection Health" } ?? "Connection Health")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ConnectionChipModel.accessibilityLabel)
        .accessibilityValue(model.accessibilityValue)
        .accessibilityHint("Opens Connection Health")
        .accessibilityAddTraits(.isButton)
    }

    private func pill(_ model: ConnectionChipModel) -> some View {
        TTStatusPill(
            text: model.text,
            kind: Self.bannerKind(model.tone),
            showsDot: model.glyph == .dot,
            icon: icon(model),
            showsSpinner: model.glyph == .spinner && !reduceMotion,
            glyphTint: model.tone == .neutral ? .ttTextTertiary : nil
        )
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private func icon(_ model: ConnectionChipModel) -> String? {
        switch model.glyph {
        case .symbol(let name): return name
        case .spinner: return reduceMotion ? ConnectionChipModel.reducedMotionReconnectSymbol : nil
        case .dot: return nil
        }
    }

    /// Timeline entries at each moment `ConnectionFormat.short` changes for a count from `since`.
    struct CountSchedule: TimelineSchedule {
        let since: TimeInterval

        func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
            // uptime → wall clock, fixed once per schedule.
            let offset = Date().timeIntervalSinceReferenceDate - DeviceLink.uptime()
            var next = startDate
            return AnyIterator {
                defer {
                    let elapsed = next.timeIntervalSinceReferenceDate - offset - since
                    next = next.addingTimeInterval(ConnectionFormat.nextChange(after: elapsed))
                }
                return next
            }
        }
    }

    /// Reconnecting has no banner kind of its own: the info surface with a tertiary glyph.
    static func bannerKind(_ tone: ConnectionTone) -> TTBannerKind {
        switch tone {
        case .success: return .success
        case .info, .neutral: return .info
        case .warning: return .warning
        case .error: return .error
        }
    }
}

#if DEBUG
#Preview("ConnectionStatusChip — 6 states") {
    let states: [LivenessState] = [.live(link: .usb), .background(since: 0), .hang(lagMs: 812),
                                   .paused(for: 12), .reconnecting(for: 4), .disconnected(.cableUnplugged)]
    return VStack(alignment: .leading, spacing: TTSpacing.sm) {
        ForEach(Array(states.enumerated()), id: \.offset) { _, state in
            ConnectionStatusChip(model: .make(liveness: state, activePath: .usb, now: 95))
        }
    }
    .padding(TTSpacing.lg)
    .background(Color.ttBackground)
}
#endif
