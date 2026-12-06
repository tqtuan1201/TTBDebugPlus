# Connection Guide — iOS ↔ DebugKit

A quick reference for connecting your iOS app to DebugKit on Mac. For the full integration (SPM, sending logs and API calls), see [README.md](README.md). This page is only about **connecting**. Wire format and security: [Protocol/PROTOCOL.md](Protocol/PROTOCOL.md).

## TL;DR

1. Add `TTBaseUIKit` 3.0 to your iOS app (SPM `from: "3.0.0"` or CocoaPods `~> 3.0`, iOS 15+).
2. Call `TTDebugBridge.start()` at launch, inside `#if DEBUG`.
3. Open **DebugKit** on your Mac. A device on **USB** or a **Simulator** app appears on its own — no button, no Info.plist key, no permission prompt.
4. For **Wi-Fi** or **Relay**: pair once with a QR (below).

The device listens; the Mac connects. There is no server to start on the Mac.

## Code

```swift
#if DEBUG
import TTBaseUIKit

// In application(_:didFinishLaunchingWithOptions:) or your App's init
TTDebugBridge.start()                                   // USB + Simulator + paired Wi-Fi
// TTDebugBridge.start(.init(relay: URL(string: "wss://relay.example.com")))  // + relay
// TTDebugBridge.start(.init(lan: false))               // USB + Simulator only
#endif
```

`start()` is safe to call more than once and from any thread. `stop()` closes everything; `restart()` starts again with the last config.

## 4 ways to connect

| Path | When | Setup |
|---|---|---|
| **USB** | iPhone plugged into the Mac | None. Paired automatically over the cable on first connect. |
| **Simulator** | App running in the iOS Simulator on this Mac | None. |
| **Wi-Fi (LAN)** | Same Wi-Fi, no cable | Pair once: Mac → **Pair with QR…** (device menu or Connection Health); iPhone → Debug Bridge panel → **Scan**. Needs the 2 Info.plist keys below. |
| **Relay** | Different networks (remote / WFH) | Mac → Settings → Relay, enter the relay URL (or host it from this Mac). Then pair with QR — the code carries the relay URL. |

When more than one path works, DebugKit uses USB, then Simulator, then Wi-Fi, then Relay, and switches without losing records.

**Info.plist** — only for Wi-Fi. iOS asks for Local Network access only after the first QR pairing, never before:
```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Required for connecting to DebugKit on macOS to stream debug logs.</string>
<key>NSBonjourServices</key>
<array>
    <string>_ttbdebug._tcp</string>
</array>
```

**Pairing in code** (if you show your own scanner): `try TTDebugBridge.pair(fromQR: code)`. QR codes expire after 5 minutes. Forget a Mac with `TTDebugBridge.unpair(macId:)`; list them with `TTDebugBridge.pairedMacs`.

## Security

Every session is authenticated with HMAC-SHA256 from the pairing secret (kept in the Keychain on both sides). A relay only forwards bytes — it cannot read or forge a session. See [PROTOCOL.md](Protocol/PROTOCOL.md).

## How to tell which path is active

Each device in the sidebar shows a channel badge: **USB**, **SIM**, **LAN** or **Relay**, with a green dot while live. In the app, watch the state:

```swift
for await state in TTDebugBridge.states {
    // .idle, .listening(port:), .live(peer) — peer.path is .usb/.simulator/.lan/.relay —, .suspended, .failed
}
```

## Troubleshooting (top 3)

| Symptom | Cause | Fix |
|---|---|---|
| USB / Simulator device never appears | `start()` not called, or a Release build | Check `TTDebugBridge.start()` runs in the DEBUG build; `TTDebugBridge.state` should be `.listening` |
| Wi-Fi device shows "Needs pairing" | Not paired yet, or the pairing was removed | Mac → **Pair with QR…**, scan from the Debug Bridge panel |
| Wi-Fi never connects after pairing | Local Network access denied, or the Info.plist keys are missing | iPhone Settings → Privacy & Security → Local Network → enable the app; check both keys above |

More detail: [README.md](README.md) → Troubleshooting, or the in-app **Integration Guide** tab in DebugKit.
