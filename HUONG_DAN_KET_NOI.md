# Hướng dẫn kết nối — iOS ↔ TTBDebugPlus

Tài liệu ngắn về cách nối app iOS với TTBDebugPlus trên Mac. Hướng dẫn tích hợp đầy đủ (thêm SDK, gửi log và API) nằm ở [README.md](README.md). Trang này chỉ nói về **kết nối**. Định dạng dữ liệu và bảo mật: [Protocol/PROTOCOL.md](Protocol/PROTOCOL.md).

## Tóm tắt nhanh

1. Thêm `TTBaseUIKit` 3.0 vào app iOS (SPM `from: "3.0.0"` hoặc CocoaPods `~> 3.0`, iOS 15 trở lên).
2. Gọi `TTDebugBridge.start()` lúc app khởi động, đặt trong `#if DEBUG`.
3. Mở **TTBDebugPlus** trên Mac. Máy cắm **USB** hoặc app chạy trên **Simulator** tự hiện ra — không cần bấm gì, không cần key Info.plist, không có hộp thoại xin quyền.
4. Muốn dùng **Wi-Fi** hoặc **Relay**: ghép một lần bằng mã QR (xem bên dưới).

Thiết bị mở cổng chờ, Mac là bên chủ động nối vào. Trên Mac không có "server" nào cần bật.

## Code

```swift
#if DEBUG
import TTBaseUIKit

// Trong application(_:didFinishLaunchingWithOptions:) hoặc init của App
TTDebugBridge.start()                                   // USB + Simulator + Wi-Fi đã ghép
// TTDebugBridge.start(.init(relay: URL(string: "wss://relay.example.com")))  // thêm relay
// TTDebugBridge.start(.init(lan: false))               // chỉ USB + Simulator
#endif
```

Gọi `start()` nhiều lần, từ luồng nào cũng được. `stop()` đóng hết; `restart()` chạy lại với cấu hình lần trước.

## 4 cách kết nối

| Đường | Khi nào | Cần làm gì |
|---|---|---|
| **USB** | iPhone cắm cáp vào Mac | Không gì cả. Lần đầu cắm cáp tự ghép. |
| **Simulator** | App chạy trên iOS Simulator của chính Mac này | Không gì cả. |
| **Wi-Fi (LAN)** | Cùng mạng Wi-Fi, không cắm cáp | Ghép một lần: Mac → **Pair with QR…** (menu thiết bị hoặc Connection Health); iPhone → màn Debug Bridge → **Scan**. Cần 2 key Info.plist bên dưới. |
| **Relay** | Khác mạng (làm từ xa, ở nhà) | Mac → Settings → Relay, nhập URL relay (hoặc chạy relay ngay trên Mac này). Sau đó ghép QR — mã QR mang theo URL relay. |

Khi có nhiều đường cùng dùng được, TTBDebugPlus ưu tiên USB, rồi Simulator, rồi Wi-Fi, rồi Relay, và đổi đường mà không mất log.

**Info.plist** — chỉ cần cho Wi-Fi. iOS chỉ hỏi quyền Local Network sau lần ghép QR đầu tiên, không bao giờ hỏi trước:
```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Required for connecting to TTBDebugPlus on macOS to stream debug logs.</string>
<key>NSBonjourServices</key>
<array>
    <string>_ttbdebug._tcp</string>
</array>
```

**Ghép bằng code** (khi app tự làm màn quét QR): `try TTDebugBridge.pair(fromQR: code)`. Mã QR hết hạn sau 5 phút. Bỏ ghép một Mac bằng `TTDebugBridge.unpair(macId:)`; xem danh sách bằng `TTDebugBridge.pairedMacs`.

## Bảo mật

Mỗi phiên được xác thực bằng HMAC-SHA256 từ khoá ghép (lưu trong Keychain ở cả hai bên). Relay chỉ chuyển byte, không đọc được và không giả được phiên. Xem [PROTOCOL.md](Protocol/PROTOCOL.md).

## Biết đang dùng đường nào

Mỗi thiết bị ở sidebar có nhãn kênh **USB**, **SIM**, **LAN** hoặc **Relay**, kèm chấm xanh khi đang nối. Trong app có thể theo dõi trạng thái:

```swift
for await state in TTDebugBridge.states {
    // .idle, .listening(port:), .live(peer) — peer.path là .usb/.simulator/.lan/.relay —, .suspended, .failed
}
```

## Xử lý sự cố (3 lỗi hay gặp)

| Triệu chứng | Nguyên nhân | Cách sửa |
|---|---|---|
| Máy USB / Simulator không hiện | Chưa gọi `start()`, hoặc đang chạy bản Release | Kiểm tra `TTDebugBridge.start()` có chạy trong bản DEBUG; `TTDebugBridge.state` phải là `.listening` |
| Máy Wi-Fi báo "Needs pairing" | Chưa ghép, hoặc đã bỏ ghép | Mac → **Pair with QR…**, quét từ màn Debug Bridge |
| Đã ghép mà Wi-Fi vẫn không nối | Bị từ chối quyền Local Network, hoặc thiếu key Info.plist | iPhone: Cài đặt → Quyền riêng tư & Bảo mật → Mạng cục bộ → bật cho app; kiểm tra 2 key ở trên |

Chi tiết hơn: [README.md](README.md) → Troubleshooting, hoặc tab **Integration Guide** trong TTBDebugPlus.
