# DebugKit

**Explore. Diagnose. Debug.**

**A professional-grade companion app for debugging iOS applications in real-time.**

View logs, inspect network requests, export to Postman, analyze API performance, capture remote screenshots, and manage debug sessions — all from your desktop with zero configuration.

<p align="center">
  <img src="AppDesign/02.png" alt="DebugKit — macOS Companion Debugger" width="900"/>
</p>

| | |
|---|---|
| **Platform (Native)** | macOS 14.0+ (this repo — SwiftUI) |
| **Platform (KMP)** | macOS 11.0+, Windows 10+, Linux — [KMP Desktop Edition](https://github.com/tttrung430/ttbdebugplus) |
| **Architecture** | SwiftUI / Compose Multiplatform + Bonjour (mDNS) + WebSocket |
| **Version** | 2.0.0 (build 15) — DebugKit 2.0, Wire v1 |
| **iOS SDK** | Included in [TTBaseUIKit](https://github.com/tqtuan1201/TTBaseUIKit) **v3.0.0+** (iOS 15+). Apps on SDK 2.x need DebugKit 1.x. |
| **Download** | [DebugKit-Installer.dmg](https://github.com/tqtuan1201/TTBDebugPlus/blob/dev/apps-build-dmg/DebugKit-Installer.dmg) (always latest on `dev`; still 1.2.1 until the notarized 2.0.0 build is published) |
| **Documentation** | [Official Docs](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ttbdebugplus.html) |

---

## Editions

| Edition | Repo | Stack | Platforms | Best for |
|---|---|---|---|---|
| **Native macOS** (this repo) | [tqtuan1201/TTBDebugPlus](https://github.com/tqtuan1201/TTBDebugPlus) | SwiftUI + AppKit | macOS 14.0+ | Full feature set, DMG install, deepest macOS integration |
| **KMP Desktop** | [tttrung430/ttbdebugplus](https://github.com/tttrung430/ttbdebugplus) | Compose Multiplatform (Kotlin) | macOS 11.0+, Windows 10+, Linux | Cross-platform teams on Windows / Linux / older macOS |

> ⚠️ **DebugKit 2.0 / TTBaseUIKit 3.0 use a new wire protocol ([Wire v1](Protocol/PROTOCOL.md))** and do not talk to the 2.x protocol. Until the KMP edition adopts Wire v1, use it only with apps on TTBaseUIKit 2.x.

### KMP Desktop Edition (Windows / Linux / macOS)

Cross-platform rewrite in **Compose Multiplatform (Kotlin)** with feature parity for the core debugging experience:

- Live Console, Network Inspector v2, Device Control, Performance Monitor, JSON Editor
- Build with JDK 17+: `cd TTBDebugPlusKMP && ./gradlew run`
- Package native installers (`.dmg` / `.msi` / `.deb` / `.rpm`): `./gradlew packageDistributionForCurrentOS`
- Linux CI packages `.deb` and `.rpm` on every push to `main`

→ Full guide: [github.com/tttrung430/ttbdebugplus](https://github.com/tttrung430/ttbdebugplus)

---

## How It Works

The **iOS app listens, the Mac connects** — there is no server to start on the Mac. DebugKit finds the device on four paths and picks the best one (USB → Simulator → Wi-Fi → Relay):

```
┌──────────────┐  USB (usbmuxd) · Simulator (loopback)   ┌──────────────────────┐
│   iOS App    │ ◄───────────────────────────────────── │  DebugKit (macOS)    │
│ TTDebugBridge│  Wi-Fi (Bonjour _ttbdebug._tcp, paired) │  dials the device,   │
│  listens     │  Relay (WebSocket, paired)              │  stores to LogStore  │
└──────────────┘  Wire v1 · HMAC-SHA256 every frame      └──────────────────────┘
```

- **USB and Simulator** work with no setup: open DebugKit, run the app.
- **Wi-Fi and Relay** need one QR pairing. iOS asks for Local Network access only after that.
- Records are kept in a ring buffer on the device and resent after a drop, so nothing is lost on reconnect. Protocol: [Protocol/PROTOCOL.md](Protocol/PROTOCOL.md). Connection quick reference: [CONNECTION_GUIDE.md](CONNECTION_GUIDE.md) · [Tiếng Việt](HUONG_DAN_KET_NOI.md).

---

## Features

### 📋 Live Console
- Filter by level: `Error`, `Warning`, `Info`, `Debug`
- Full-text search with highlight matching
- Click to expand JSON payload details
- Auto-scroll LIVE mode

### 🌐 Network Inspector v2
- **JSON Tree Viewer** — collapsible nodes, Pretty / Tree / Raw modes
- **Deep Search** — filter by URL, Body, Headers scopes
- **Pin/Bookmark** ⭐ requests, waterfall timing bars
- **Export** as cURL, Postman Collection (v2.1), context menus
- **API Analytics Dashboard** — method/status distribution, slowest requests

### 📱 Device Control
- Remote screenshot capture & recording
- Toggle Dark Mode, Reduced Motion
- App lifecycle: Launch, Kill, Reset Sandbox
- Accessibility overrides

### 📊 Performance Monitor
- CPU & Memory usage charts
- FPS counter and disk usage
- Network bandwidth monitoring
- Slow request & duplicate detection

### 📝 Feedback Reporter
- Create structured bug reports
- Auto-tag: UI/UX, Network, Crash
- Attach annotated screenshots (full drawing tools: pen, arrow, rectangle, text, color picker)
- Export as Markdown

### 🔄 Export & Share v2
- **Postman Collection v2.1** — one-click import
- **cURL** for Terminal replay
- **HAR export** and **session files** (`.ttbsession`) read from the local LogStore — share debug sessions between team members
- Context menu: copy URL, headers, body, JSON payload

### 🛠 Dev Tools — JSON Editor
- Professional JSON Editor with Code, Tree, Graph, and Split views
- Syntax highlighting, search, format, minify, and diff
- Adjustable font size (10–24 px, shared by the editor and every JSON viewer): `Aa` toolbar popover, ⌘= / ⌘− / ⌘0
- Show both panes or only one: Split / Code only / Tree only, ⌥⌘1 / ⌥⌘2 / ⌥⌘3

### 🖥 Dev Tools — Localhost Servers
- Discover TCP listeners on your Mac (port, PID, process name)
- Save project servers (command + working directory + preferred port)
- Start / stop / restart with live log tail
- Soft-stop or force-kill with confirmation; protect DebugKit debug ports
- Port conflict sheet when a preferred port is already in use

### 🎨 Dev Tools — Color Picker
- Sample any on-screen pixel with the system eyedropper (`NSColorSampler`)
- Export developer-ready formats: Hex, RGB, HSL, SwiftUI, UIColor, NSColor, CSS
- Session palette (today’s colors) with export as JSON
- WCAG contrast checker (foreground / background → AA / AAA)
- Design token match against DebugKit semantic colors (e.g. `.ttPrimary`)

---

## Installation (Native macOS App)

1. **Download** — [DebugKit-Installer.dmg](https://github.com/tqtuan1201/TTBDebugPlus/blob/dev/apps-build-dmg/DebugKit-Installer.dmg)
   (always the latest build from the `dev` branch)
2. **Install** — Open the DMG, drag **DebugKit** to your Applications folder
3. **Launch** — Open DebugKit from Applications. It sits in the menu bar ready to go

### Windows / Linux / cross-platform macOS

Use the **KMP Desktop Edition** instead:

1. Clone [tttrung430/ttbdebugplus](https://github.com/tttrung430/ttbdebugplus)
2. Requires **JDK 17+**
3. Run: `cd TTBDebugPlusKMP && ./gradlew run`
4. Or package for your OS: `./gradlew packageDistributionForCurrentOS`  
   Output: `TTBDebugPlusKMP/build/compose/binaries/main/`

---

## iOS SDK Integration

<!-- NOTE: This section mirrors the 6-step in-app guide in
     TTBDebugPlus/source/TTBDebugPlus/Views/Guide/IntegrationGuideView.swift's `steps` array
     (same content, shown inside the macOS app too). Keep both in sync when editing either one. -->

The iOS SDK is the `DebugBridge` part of **TTBaseUIKit 3.0** (iOS 15+). Wrap every call in `#if DEBUG`.

### Step 1 — Add TTBaseUIKit 3.0

**Swift Package Manager:**

```swift
dependencies: [
    .package(url: "https://github.com/tqtuan1201/TTBaseUIKit.git", from: "3.0.0")
]
```

**CocoaPods:** `pod 'TTBaseUIKit', '~> 3.0'`

### Step 2 — Start the bridge

USB and Simulator need **no Info.plist key** and show no permission prompt.

**UIKit:**

```swift
import TTBaseUIKit

func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    #if DEBUG
    TTDebugBridge.start()
    #endif
    return true
}
```

**SwiftUI:**

```swift
import TTBaseUIKit

@main
struct MyApp: App {
    init() {
        #if DEBUG
        TTDebugBridge.start()
        #endif
    }
    var body: some Scene { WindowGroup { ContentView() } }
}
```

`start()` is idempotent and thread-safe. `stop()` closes every session; `restart()` starts again with the last config.

### Step 3 — Send console and API logs

```swift
// Console — TTBPrint() replaces print(): prints to Xcode and sends to DebugKit
TTBPrint("User logged in", level: .info, subsystem: "Auth")

// Or directly
TTDebugBridge.log("Profile loaded", level: .debug, subsystem: "Network", category: "Profile")

// API — call from your network layer (URLSession is not captured automatically)
let started = Date()
let (data, response) = try await URLSession.shared.data(for: request)
#if DEBUG
let http = response as? HTTPURLResponse
TTDebugBridge.logAPI(.init(
    date: started,
    method: request.httpMethod ?? "GET",
    url: request.url?.absoluteString ?? "",
    requestHeaders: request.allHTTPHeaderFields ?? [:],
    requestBody: request.httpBody,
    status: http?.statusCode,
    responseHeaders: http?.allHeaderFields as? [String: String],
    responseBody: data,
    duration: Date().timeIntervalSince(started)
))
#endif
```

Levels: `.debug`, `.info`, `.notice`, `.warning`, `.error`, `.fault`. Bodies over `Config.maxInlineBody` (256 KB) are cut and marked truncated. Failed requests: pass `error: error.localizedDescription`.

### Step 4 — Wi-Fi (optional): Info.plist + QR pairing

Add these keys only if you want Wi-Fi. iOS asks for Local Network access after the first QR pairing, never before.

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Required for connecting to DebugKit on macOS to stream debug logs.</string>
<key>NSBonjourServices</key>
<array>
    <string>_ttbdebug._tcp</string>
</array>
<!-- Only if you use the built-in QR scanner -->
<key>NSCameraUsageDescription</key>
<string>Used to scan the DebugKit pairing QR code.</string>
```

Pair once: on the Mac choose **Pair with QR…** (device menu or Connection Health). On the iPhone open the status screen — `DebugBridgeViewController()` (UIKit) or `DebugBridgeStatusView()` (SwiftUI) — and tap **Scan**, or call `try TTDebugBridge.pair(fromQR: code)` from your own scanner. Codes expire after 5 minutes. `TTDebugBridge.pairedMacs` lists paired Macs; `TTDebugBridge.unpair(macId:)` forgets one.

### Step 5 — Relay (optional): any network

Set the relay on the Mac (Settings → Relay) and pair with QR — the code carries the relay URL. Or set it in code:

```swift
TTDebugBridge.start(.init(relay: URL(string: "wss://relay.example.com")))
TTDebugBridge.start(.init(lan: false))   // USB + Simulator only, never asks for Local Network
```

Every frame is signed with HMAC-SHA256 from the pairing secret; the relay only forwards bytes and cannot read or forge a session.

### Step 6 — Run & verify

1. Open **DebugKit** on the Mac.
2. Run the app on a USB-connected iPhone or a Simulator. It appears in the sidebar with a **USB** / **SIM** / **LAN** / **Relay** badge and a green dot.

Watch the state in the app if you need to:

```swift
Task {
    for await state in TTDebugBridge.states {
        print("[Debug] bridge:", state)   // .idle · .listening(port:) · .live(peer) · .suspended · .failed
    }
}
```

**Config** (all optional): `TTDebugBridge.Config(lan: true, relay: nil, maxInlineBody: 256 * 1024, ringBufferBytes: 10 * 1024 * 1024, portRange: 47810...47825, deviceName: nil)`.

---

## Complete Working Example

```swift
import UIKit
import TTBaseUIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        #if DEBUG
        TTDebugBridge.start()
        TTBPrint("App launched", level: .info, subsystem: "App")
        #endif
        return true
    }
}

// Network layer:
// #if DEBUG
// TTDebugBridge.logAPI(.init(method: "GET", url: url.absoluteString, status: 200, responseBody: data, duration: 0.123))
// #endif
```

---

## Troubleshooting

### 📱 USB / Simulator device not appearing
- Check `TTDebugBridge.start()` runs in the DEBUG build; `TTDebugBridge.state` should be `.listening(port:)`.
- `.failed(.noFreePort)`: every port in `47810...47825` is taken — pass another `portRange`.
- For USB, unlock the iPhone and trust this Mac once.

### 📶 Wi-Fi device shows "Needs pairing"
The device was never paired, or the pairing was removed. Mac → **Pair with QR…**, scan from the status screen.

### 🛡️ Wi-Fi never connects after pairing
- `NSLocalNetworkUsageDescription` / `NSBonjourServices` missing ([Step 4](#step-4--wi-fi-optional-infoplist--qr-pairing)), or Local Network access was denied: iPhone Settings → Privacy & Security → Local Network → enable the app. USB still works meanwhile.

### 🌙 App went to the background
The bridge sends `bye{suspended}` and closes the listener; the Mac shows the device as suspended and reconnects when the app returns. Records made meanwhile are resent from the ring buffer.

### 🔒 Keep it out of Release builds
Wrap every bridge call in `#if DEBUG ... #endif`.

---

## Links

- 📖 [Official Documentation](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ttbdebugplus.html)
- 📦 [TTBaseUIKit on GitHub](https://github.com/tqtuan1201/TTBaseUIKit)
- 🚀 [Getting Started with TTBaseUIKit](https://tqtuan1201.github.io/public/docs/ttbaseuikit/getting-started.html)
- ⬇️ [Download Native macOS App (latest)](https://github.com/tqtuan1201/TTBDebugPlus/blob/dev/apps-build-dmg/DebugKit-Installer.dmg)
- 🪟 [KMP Desktop Edition (Windows / Linux / macOS)](https://github.com/tttrung430/ttbdebugplus) — Compose Multiplatform by [@tttrung430](https://github.com/tttrung430)

---

## License

DebugKit is included with [TTBaseUIKit](https://github.com/tqtuan1201/TTBaseUIKit). Download the native macOS app or the [KMP Desktop Edition](https://github.com/tttrung430/ttbdebugplus), add the SDK, and start debugging in under 5 minutes.
