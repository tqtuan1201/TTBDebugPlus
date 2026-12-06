# TTBDebug Wire Protocol v1

> **Nguồn sự thật** cho giao thức giữa TTBaseUIKit 3.0.0 (`Support/DebugBridge/`) và TTBDebugPlus (`Services/Wire`, target `DebugCore`).
> Khi code hai phía khác file này: sửa file này trước, cập nhật golden fixtures (`fixtures/`), rồi sửa code.
> Thiết kế và lý do: `plans/2026-12-02-live-debug-upgrade/2-TECH_DESIGN.md` §2–§5.

Từ khoá **PHẢI / KHÔNG ĐƯỢC / NÊN** dùng theo nghĩa RFC 2119.

## 1. Tóm tắt

- **Vai:** thiết bị iOS là **server** (listener WebSocket), Mac là **client**.
- **Phiên bản:** `protoVer = 1`. Khác phiên bản → `bye{protoMismatch}`. Không có tương thích ngược với giao thức trước 3.0.
- **Đơn vị truyền:** một envelope nhị phân = một WebSocket message opcode `binary`. Message `text` → bỏ qua.
- **Kênh:** mỗi phiên có một kết nối `control` (bắt buộc) và tối đa một kết nối `media` (tuỳ chọn). Mỗi kết nối tự handshake.
- **Không dựa vào im lặng để cắt kết nối.** Liveness do Mac suy ra (§9).

## 2. Transport

| Đường | Cách Mac tới được listener | Ghi chú |
|---|---|---|
| USB | usbmuxd `Connect{DeviceID, PortNumber}` → bridge loopback → WebSocket | Listener iOS bind `127.0.0.1` |
| Simulator | `127.0.0.1:<port>` đọc từ file rendezvous (§2.2) | Dự phòng: quét dải port |
| LAN | Bonjour `_ttbdebug._tcp`, TXT `{did, v}` | Chỉ bật khi đã ghép bằng QR |
| Relay | Cả hai bên nối ra relay, vào chung `room` (§8) | Relay chỉ chuyển byte |

### 2.1 Port
Listener **PHẢI** thử lần lượt `47810…47825` và dùng port đầu tiên mở được. Hết dải → trạng thái lỗi "no free port", không có fallback.
Trên Simulator listener cũng thử dải trước (để Mac quét port vẫn tìm được khi không đọc được file rendezvous, EC-10). Chỉ khi hết dải **và** app có rendezvous (§2.2) thì mới dùng port 0 (hệ thống chọn); port đó chỉ tìm được qua file. Mọi port đều công bố qua rendezvous (sửa đổi B7, 2026-12-02).

WebSocket: path `/`, không subprotocol, `maximumMessageSize = 17 MiB`. Ping/pong là WebSocket control frame; **chỉ Mac** gửi ping (mỗi 1 s), thiết bị tự trả pong (`autoReplyPing`). Thiết bị **KHÔNG ĐƯỢC** dựa vào pong (iOS 15 báo lỗi 89 cho `setPongHandler`).

### 2.2 File rendezvous (Simulator)
Đường dẫn: `$SIMULATOR_HOST_HOME/Library/Application Support/TTBDebugPlus/Rendezvous/<SIMULATOR_UDID>-<pid>.json`

```json
{"bundleId":"vn.example.app","deviceId":"…","pid":20648,"port":47810,"protoVer":1,"simName":"iPhone 17 Pro Max","simUDID":"A1E0…","ts":1796196754413}
```
- Mỗi tiến trình app một file (khoá `simUDID` + `pid`): nhiều Simulator, hoặc nhiều app trong một Simulator, là nhiều hàng trên Mac (AC-6).
- Thiết bị ghi bằng atomic write sau khi listener `ready`; ghi lại khi port đổi; xoá khi `stop()`, khi vào nền và đóng listener (`bye{suspended}`), và khi app nhận `willTerminate`.
- Lúc ghi lần đầu, thiết bị xoá file của **cùng** `simUDID` mà `pid` đã chết (lần chạy trước bị kill). File của Simulator khác để Mac dọn.
- Không có `SIMULATOR_HOST_HOME`/`SIMULATOR_UDID`, hoặc không ghi được thư mục → không có file; Mac quét dải port (EC-10).
- Mac theo dõi thư mục, **PHẢI** debounce (một lần ghi atomic sinh 2 sự kiện) và **PHẢI** xoá file có `kill(pid, 0)` trả `ESRCH` (app bị kill không kịp xoá — đã kiểm A0.1).

### 2.3 LAN (Bonjour)
- Listener LAN là một listener thứ hai, bind **mọi interface** trên port do hệ thống chọn (port 0). Port chỉ công bố qua Bonjour `_ttbdebug._tcp`, TXT `{"did": deviceId, "v": "1"}`; Mac không quét dải port cho LAN.
- Chỉ mở khi bridge đang chạy (không ở nền), `Config.lan` bật **và** có ít nhất một Mac đã ghép bằng QR. Ghép lại qua USB giữ dấu QR (và `relay`) của Mac đó. Bỏ ghép Mac QR cuối cùng → đóng listener LAN; phiên đang chạy kết thúc theo cách thường.
- Mac chưa ghép nối vào qua LAN nhận `bye{pairRequired}` (§6.4); mọi frame sau handshake có HMAC (§6.3).
- App tích hợp **PHẢI** khai `NSLocalNetworkUsageDescription` và `NSBonjourServices` = `_ttbdebug._tcp`. Thiếu → listener LAN lỗi, thiết bị ghi log và USB / Simulator / relay vẫn chạy.

## 3. Envelope

```
+--------+--------+-----------+-----------+-----------------+----------------+
| type   | flags  | seq       | len       | payload         | hmac           |
| u8     | u8     | varint    | varint    | len byte        | 32 byte nếu    |
|        |        |           |           |                 | flags.bit1 = 1 |
+--------+--------+-----------+-----------+-----------------+----------------+
```

### 3.1 Trường
- **varint:** LEB128 không dấu, tối đa 10 byte (UInt64). **PHẢI** là dạng ngắn nhất; dạng dài hơn cần thiết (ví dụ `0x80 0x00`) → bỏ frame.
- **len:** số byte payload **trên dây** (sau nén). Tối đa `16 777 216` (16 MiB). Lớn hơn → dùng chunk (§3.4).
- **flags:**

| Bit | Tên | Nghĩa |
|---|---|---|
| 0 | `deflate` | Payload là raw DEFLATE (RFC 1951, không header zlib/gzip — `COMPRESSION_ZLIB` của Apple) |
| 1 | `hmac` | Có 32 byte HMAC-SHA256 ở cuối |
| 2 | `replay` | Frame lấy từ lần chạy trước của app (§7.3) |
| 3 | `chunk` | Payload là một mảnh (§3.4) |
| 4 | `lastChunk` | Mảnh cuối (chỉ hợp lệ khi bit 3 = 1) |
| 5–7 | — | Dự trữ, **PHẢI** = 0. Khác 0 → bỏ frame |

- Tổng độ dài envelope **PHẢI** bằng đúng `header + len (+32)`. Thừa hoặc thiếu byte → bỏ frame.

### 3.2 Gửi
1. Tạo payload gốc (JSON theo §4, hoặc nhị phân). Frame `replay` (§7.3): đặt header replay `[originSessionId 16][originSeq u64]` trước payload gốc.
2. Nếu kết quả bước 1 > `16 777 216 − 12` byte: chia thành mảnh, mỗi mảnh = `[chunkId u64][index u32][data]` (§3.4). Không thì giữ nguyên một khối.
3. Với từng mảnh (hoặc khối): nén nếu nó > 4096 byte **và** type không thuộc media (`0x31`). Chỉ đặt `deflate` khi bản nén nhỏ hơn. Header chunk và header replay nằm **bên trong** phần nén.
4. Ghi header, payload; nếu cần HMAC (§6.3) thì tính HMAC trên **mọi byte đứng trước trường hmac** (`type‖flags‖seq‖len‖payload` đúng như trên dây) và nối vào cuối.

### 3.3 Nhận (đúng thứ tự)
1. Parse header; kiểm bit dự trữ, varint dạng ngắn, độ dài.
2. Nếu type yêu cầu HMAC (§6.3) mà thiếu cờ → `bye{badHmac}` + đóng. Có cờ → kiểm HMAC bằng so sánh thời gian hằng; sai → `bye{badHmac}` + đóng.
3. Kiểm `seq` (§5). Sai → bỏ frame, ghi cảnh báo, **không** đóng.
4. Giải nén nếu có `deflate`; kết quả > 16 MiB → bỏ frame.
5. Nếu có `chunk`: tách header chunk, ghép; chưa đủ mảnh thì dừng ở đây.
6. Nếu có `replay`: tách header replay (dedupe §7.3).
7. Dispatch theo type. Type không biết → bỏ qua (không lỗi).

### 3.4 Chunk
Payload của mỗi mảnh: `[chunkId: u64 big-endian][index: u32 big-endian][data]`. Mọi mảnh cùng `type`, `index` bắt đầu từ 0 và liên tiếp, mảnh cuối có `lastChunk`. Bên nhận giữ tối đa 2 chunkId đang ghép mỗi kết nối, tổng ≤ 64 MiB; vượt → bỏ chunk cũ nhất. Nén (nếu có) áp dụng cho từng mảnh.

## 4. Payload

- JSON: UTF-8, `sortedKeys`, không khoảng trắng, không escape `/` (`JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]`). Trường tuỳ chọn không có giá trị thì **bỏ hẳn key** (không ghi `null`).
- Thời gian: `ts` = mili giây Unix (`Int64`).
- `UUID`: chuỗi viết hoa có gạch (`9F2C…`). Ở dạng nhị phân: 16 byte theo thứ tự RFC 4122.
- Byte (nonce, secret) trong JSON: base64 chuẩn có padding.
- Số nguyên nhị phân: big-endian.

## 5. Sequence

| Chiều / kênh | Phạm vi của `seq` | Bắt đầu |
|---|---|---|
| Thiết bị → Mac, `control`, **type dữ liệu** (`consoleLog`, `apiLog`, `perfMetrics`, `deviceInfo`, kể cả frame `replay` của chúng) | **Phiên** (`sessionId`): tiếp tục qua các lần nối lại, lưu trong ring buffer | 1 khi phiên mới |
| Thiết bị → Mac, `control`, type còn lại (`heartbeat`, `commandResult`, `bye` sau handshake, …) | Kết nối | 1 mỗi kết nối |
| Thiết bị → Mac, `media` | Kết nối | 1 mỗi kết nối |
| Mac → thiết bị (cả hai kênh) | Kết nối | 1 mỗi kết nối |

- **Frame handshake** — `hello`, `helloAck`, `pairRequest`, `pairResult`, `relayHello` và `bye` gửi trước khi handshake xong — **PHẢI** có `seq = 0` và **không** qua bước kiểm `seq`. Chúng được chống phát lại bằng nonce mới mỗi kết nối + HMAC. Lý do: Mac chỉ biết phạm vi phiên của thiết bị sau khi đọc `helloAck.sessionId`, và luồng ghép lại (§6.4) gửi lại `hello` trên cùng kết nối.
- Mọi frame khác (kể cả `resume`, `ack`, heartbeat) lấy số kế tiếp từ bộ đếm của chiều đó, bắt đầu từ 1. Có thể có khoảng trống (frame không lưu ring).
- Frame không phải handshake mà có `seq = 0` → bỏ.
- Bên nhận giữ `maxSeqAccepted` theo phạm vi trên; frame có `seq ≤ maxSeqAccepted` → bỏ (chống phát lại + chống trùng).
- Thiết bị → Mac `control` có **hai** bộ đếm và Mac giữ **hai** `maxSeqAccepted` riêng: một cho type dữ liệu (phạm vi phiên), một cho type còn lại (phạm vi kết nối). Type dữ liệu = type đi làn `data` của bộ lập lịch gửi (`2-TECH_DESIGN.md` §4.2). Lý do: frame điều khiển được gửi chen trước hàng record ring đang chờ; nếu chung một bộ đếm, seq lớn hơn của nó đẩy cổng Mac lên và record ring gửi sau bị bỏ oan, còn `ack` mang seq đó sẽ đánh dấu nhầm record chưa gửi là đã nhận (sửa đổi B5, 2026-12-02).
- `maxSeqAccepted` **dữ liệu** của Mac **PHẢI** chính là `lastSeqReceived` Mac gửi trong `resume` (§7.2), và là giá trị `ack` (§7.1). Vì TCP giữ thứ tự và thiết bị gửi type dữ liệu theo seq tăng, mọi frame dữ liệu có `seq ≤ maxSeqAccepted` đã tới Mac.
- Type dữ liệu trong tương lai **PHẢI** đi qua ring (có seq phiên); type nào không lưu ring thì phải chuyển sang làn `control`.

## 6. Handshake, ghép, khoá

### 6.1 Danh tính
- `deviceId`: UUID sinh lần đầu, lưu Keychain thiết bị (không dùng `identifierForVendor`).
- `macId`: UUID sinh lần đầu, lưu Keychain Mac.
- `pairingSecret`: 32 byte ngẫu nhiên cho cặp `(macId, deviceId)`. Thiết bị lưu theo `macId`, Mac lưu theo `deviceId`.
- `UNPAIRED_KEY` = `SHA256("ttbdebug/v1/unpaired")` (32 byte, công khai). Dùng khi chưa có secret; chỉ chứng minh frame không bị hỏng, **không** xác thực.

### 6.2 Luồng
```
Mac                                           Thiết bị
 |-- hello{macId, nonceM, channel, ts, …} ---->|   ký bằng K0
 |                                             |   kiểm protoVer, |ts-now| ≤ 60 s, HMAC, số phiên
 |<-- helloAck{deviceId, sessionId, nonceD,…} -|   ký bằng K0
 |   cả hai: sessionKey = HKDF(K0, nonceM‖nonceD, "ttbdebug/v1/"+channel)
 |-- resume{…} (chỉ control) ----------------->|   ký bằng sessionKey
 |<== frame dữ liệu / heartbeat … ============ |
```
- `K0` = `pairingSecret` của cặp nếu Mac có, ngược lại `UNPAIRED_KEY`.
- Thiết bị chọn khoá kiểm `hello` theo `macId` đọc từ payload (parse trước, kiểm sau).
- `sessionKey = HKDF<SHA256>(inputKeyMaterial: K0, salt: nonceM ‖ nonceD, info: UTF8("ttbdebug/v1/" + channel), outputByteCount: 32)`. `nonceM`, `nonceD`: 16 byte ngẫu nhiên mỗi kết nối.
- Kết quả kiểm `hello` ở thiết bị:

| Điều kiện | Phản hồi |
|---|---|
| `protoVer ≠ 1` | `bye{protoMismatch}` (ký `UNPAIRED_KEY`), đóng |
| `|ts − now| > 60 s` | `bye{clockSkew}`, đóng (EC-4) |
| HMAC sai với khoá đã chọn | `bye{badHmac}`, đóng |
| Đã có 2 kết nối `control` sống | `bye{busy}`, đóng (EC-13) |
| Ký `UNPAIRED_KEY` (hoặc `macId` lạ), đường USB/Simulator | `helloAck{needsPair: true}` ký `UNPAIRED_KEY` → chờ `pairRequest` |
| Ký `UNPAIRED_KEY` (hoặc `macId` lạ), đường LAN/relay | `bye{pairRequired}` ký `UNPAIRED_KEY`, đóng |
| Hợp lệ | `helloAck` ký `pairingSecret` |

Thiết bị biết đường của kết nối: listener `127.0.0.1` = USB/Simulator; listener mọi interface = LAN; `RelayLink` = relay.

### 6.3 Frame nào phải có HMAC
- **USB / Simulator:** chỉ các type cột HMAC = "có" ở §10.
- **LAN / relay:** **mọi** frame sau `helloAck` (relay đọc được byte, LAN không tin được mạng).
- Trước khi có `sessionKey`: `hello`, `helloAck`, `bye` ký bằng `K0`. Sau đó mọi HMAC dùng `sessionKey`.

### 6.4 Ghép
- **USB / Simulator:** sau `helloAck{needsPair}`, Mac sinh secret 32 byte, gửi `pairRequest{macId, macName, secret}` (ký `sessionKey` suy từ `UNPAIRED_KEY`; secret đi rõ trên đường loopback/USB — chấp nhận). Thiết bị lưu Keychain, trả `pairResult{ok}`. Mac gửi lại `hello` **trên cùng kết nối** ký bằng secret mới; thiết bị bắt đầu lại handshake (frame handshake vẫn `seq = 0`; bộ đếm Mac → thiết bị của frame khác không reset).
- Nếu thiết bị đã có secret cho `macId` nhưng Mac gửi `UNPAIRED_KEY` (Mac mất Keychain): trên USB/Simulator ghép lại, secret mới thay secret cũ.
- **QR (cho LAN/relay):** Mac hiện URI
  `ttbdebug://pair?v=1&m=<macId>&n=<macName percent-encoded>&s=<secret base64url không padding>&e=<hết hạn, giây Unix>[&r=<relay URL percent-encoded>]`
  Hạn 5 phút. Thiết bị từ chối URI hết hạn hoặc `v ≠ 1`.
- `unpair`: thiết bị xoá secret theo `macId`; Mac xoá theo `deviceId`. Lần sau thành chưa ghép.

## 7. Phiên, ack, resume

### 7.1 Ack
Mac gửi `ack` (payload = varint `lastSeq`) trên `control` mỗi 250 ms hoặc mỗi 256 frame, cái nào tới trước, chỉ khi `lastSeq` đổi. `lastSeq` là `maxSeqAccepted` **dữ liệu** (§5), không tính seq của heartbeat hay frame điều khiển. Thiết bị đánh dấu ring buffer đã ack tới đó.

### 7.2 Resume (chỉ `control`, ngay sau `helloAck`)
`helloAck` có `sessionId` hiện tại và `prevSessionId` nếu còn file `prev.ring` chưa gửi xong.
Mac gửi `resume`:
```json
{"lastSeqReceived":18201,"prev":{"lastSeqReceived":930,"sessionId":"…"},"sessionId":"…"}
```
- `sessionId`/`lastSeqReceived`: phiên Mac đã biết cho `deviceId` này (bỏ cả hai nếu chưa biết).
- `prev`: chỉ có khi `helloAck.prevSessionId` có mặt; `lastSeqReceived` = seq gốc lớn nhất Mac đã lưu cho phiên đó (0 nếu chưa có).

Thiết bị xử lý theo thứ tự:
1. `sessionId` trùng phiên hiện tại → gửi lại record trong ring có `seq > lastSeqReceived`, theo thứ tự tăng, với **seq gốc**. Không có `sessionId` hoặc khác phiên hiện tại (Mac mới, hoặc app đã khởi động lại) → gửi mọi record còn trong ring từ đầu. Không gửi frame dữ liệu nào trước khi nhận `resume`.
2. Có `prev` → gửi các record của `prev.ring` có seq gốc `> prev.lastSeqReceived` dưới dạng frame `replay` (§7.3).
3. Tiếp tục gửi live.

Bước 1 luôn đứng trước bước 2 nên `seq` trên dây vẫn tăng chặt (§5).

### 7.3 Frame `replay`
- `seq` trên dây = số kế tiếp của phiên **hiện tại** (không ghi vào ring hiện tại). Lúc nhận `resume`, thiết bị giữ trước một khối seq liền nhau cho các frame replay (đếm record còn trong `prev.ring`); khối dư chỉ tạo khoảng trống, được phép theo §5. Record live sinh ra trong lúc replay nhận seq sau khối đó, nên seq dữ liệu trên dây vẫn tăng chặt.
- Payload = `[originSessionId: 16 byte][originSeq: u64 big-endian][payload gốc]`. `type` giữ type gốc. Nén áp dụng trên toàn payload này.
- Thiết bị nhớ `replayEndSeq` = seq trên dây của frame replay cuối; khi nhận `ack ≥ replayEndSeq` → xoá `prev.ring`. Mất kết nối trước đó → lần sau lặp lại §7.2 bước 2.
- Mac ghi record replay vào phiên `originSessionId`, dedupe theo `(originSessionId, originSeq)`.

### 7.4 Media
Kết nối `media` gửi `hello` với `channel: "media"` và `sessionId` của phiên control. Thiết bị từ chối (`bye{badSession}`) nếu không có control sống cùng `sessionId`. Media không resume: mất kết nối thì bỏ khung đang gửi.

### 7.5 Kết thúc
- `bye{reason}` rồi đóng WebSocket (close code 1000). Bên nhận `bye` **KHÔNG ĐƯỢC** gửi thêm frame.
- Lý do: `suspended` (app vào nền, hết background task), `stopped` (`stop()`), `pairRequired`, `clockSkew`, `busy`, `badHmac`, `protoMismatch`, `badSession`.

## 8. Relay
- Room = 16 byte đầu của `HMAC-SHA256(pairingSecret, "ttbdebug/v1/room")`, viết hex thường (32 ký tự). Relay không biết secret.
- Mỗi bên mở WebSocket tới relay, gửi frame `relayHello` (không HMAC, `seq = 0`): `{"role":"device"|"mac","room":"…"}`. Relay ghép đúng một `device` với một `mac` cùng room rồi chuyển nguyên byte hai chiều; sau đó Mac bắt đầu `hello` như §6.2.
- Relay **KHÔNG ĐƯỢC** đọc hay sửa payload sau khi ghép.
- URL relay của một Mac: `Config.relay` nếu có, không thì `r=` trong QR đã ghép; chỉ chấp nhận `ws` / `wss`. QR không có `r=` xoá relay cũ của Mac đó.
- Thiết bị giữ **đúng một** socket chờ cho mỗi room (Mac + URL relay). Message đầu tiên nhận được (thường là `hello` của Mac) đánh dấu socket là *đang dùng*; thiết bị mở ngay một socket chờ mới để Mac có chỗ nối kênh media hoặc nối lại.
- Socket chờ bị rớt → quay số lại sau 0.5, 1, 2, 4, 8, 16, 30, 30… s. Bộ đếm về đầu khi có socket được dùng hoặc socket chờ đã sống ≥ 30 s.
- `stop()` / vào nền: gửi `bye` trên các phiên trước, rồi mới đóng socket relay; không mở socket chờ khi bridge không chạy.

## 9. Liveness (phía Mac — tham khảo)
Mac suy ra 6 trạng thái từ: lỗi transport, `pongAge` (WebSocket pong), `heartbeatAge`, `mainLagMs`, `appState`, thời gian nối lại. Bảng điều kiện: `2-TECH_DESIGN.md` §5. Giao thức chỉ yêu cầu:
- Thiết bị gửi `heartbeat` mỗi 1 s khi có kết nối control sống.
- Thiết bị gửi `appState` ngay khi đổi trạng thái app.
- Không bên nào đóng kết nối chỉ vì không nhận được gì.

## 10. Bảng type

Chiều: **M→D** = Mac tới thiết bị, **D→M** = thiết bị tới Mac. Kênh: **C** = control, **Md** = media.

| ID | Tên | Chiều | Kênh | HMAC (USB/Sim) | Payload |
|---|---|---|---|---|---|
| `0x01` | `hello` | M→D | C, Md | có (K0) | `{channel, macId, macName, nonceM, protoVer, sessionId?, ts}` |
| `0x02` | `helloAck` | D→M | C, Md | có (K0) | `{appInfo{build, bundleId, version}, deviceId, deviceName, isSimulator, model, needsPair?, nonceD, osVersion, pid, prevSessionId?, sessionId, simUDID?}` |
| `0x03` | `resume` | M→D | C | có | §7.2 |
| `0x04` | `ack` | M→D | C | có | varint `lastSeq` |
| `0x05` | `heartbeat` | D→M | C | không | `{appState, mainLagMs, t}` — `t` = ms Unix |
| `0x06` | `heartbeatAck` | M→D | C | không | varint `t` (lấy lại từ heartbeat) |
| `0x07` | `appState` | D→M | C | không | `{state}`: `active` \| `inactive` \| `background` |
| `0x08` | `bye` | hai chiều | C, Md | có | `{reason}` (§7.5) |
| `0x10` | `consoleLog` | D→M | C | không | mảng `[{category?, file?, level, line?, message, subsystem?, ts}]` — gom lô 50 ms, ≤ 64 KB trước nén |
| `0x11` | `apiLog` | D→M | C | không | `{durationMs?, error?, fullSize?, id, method, reqBody?, reqHeaders, resBody?, resHeaders?, status?, truncated, ts, url}` — body base64, cắt ở `maxInlineBody` |
| `0x12` | `perfMetrics` | D→M | C | không | `{cpu, fps?, memMB, threads, ts}` — mỗi 2 s khi có Mac Live; `cpu` % (100 = 1 nhân), `memMB` = `phys_footprint`, `fps` vắng ở mẫu đầu và khi app ở nền. Bản ghi ring |
| `0x13` | `deviceInfo` | D→M | C | không | `{droppedRecords, locale, model, osVersion, screen{h, scale, w}, …}` — 1 lần mỗi khi bắt đầu Live; `screen` tính bằng point. Bản ghi ring |
| `0x20` | `command` | M→D | C | có | `{args?, id, name}` — P0: `ping` → `data{t}` (ms Unix máy), `setAppearance{style: light\|dark\|system}` → `data{style}` sau khi đã áp. Lỗi: `badArgs`, `unknownCommand`. Gửi trên Md → bỏ |
| `0x21` | `commandResult` | D→M | C | có | `{data?, error?, id, ok}` |
| `0x30` | `screenshotRequest` | M→D | Md | có | `{id, quality, scale}` — `quality` kẹp 0,05…1; `scale` = tỉ lệ so với pixel gốc của màn, kẹp 0,1…1 (0,5 trên iPhone 3× → ảnh 1,5×). Gửi trên C → bỏ. Đang chụp thì các yêu cầu mới gộp lại, chỉ giữ yêu cầu mới nhất |
| `0x31` | `screenshotChunk` | D→M | Md | không | `[id: 16 byte UUID][w: u16][h: u16][JPEG]` — không nén |
| `0x40` | `pairRequest` | M→D | C | có | `{macId, macName, secret}` — **chỉ USB/Simulator**; đường khác → bỏ + `bye{badHmac}` |
| `0x41` | `pairResult` | D→M | C | có | `{ok, reason?}` |
| `0x50` | `relayHello` | → relay | — | không | `{role, room}` |

`level` của `consoleLog`: `debug` \| `info` \| `notice` \| `warning` \| `error` \| `fault`.

## 11. Giới hạn

| Mục | Giá trị |
|---|---|
| Payload một envelope (trên dây) | ≤ 16 MiB |
| Payload sau giải nén | ≤ 16 MiB |
| Chunk đang ghép mỗi kết nối | ≤ 2 chunkId, ≤ 64 MiB |
| Kết nối control đồng thời mỗi thiết bị | ≤ 2 |
| Lệch giờ cho phép | ± 60 s |
| Hạn QR ghép | 5 phút |
| Byte đang bay (chưa `.contentProcessed`) | control 2 MiB, media 8 MiB (§4.2 TECH_DESIGN) |

## 12. Golden fixtures
`fixtures/` chứa từng frame mẫu (`<tên>.bin`) và mô tả đầu vào (`<tên>.json`) với khoá và nonce cố định, cộng `vectors.json` (HKDF, varint, room, URI QR); `MANIFEST.sha256` khoá nội dung. Sinh bằng `scripts/gen-wire-fixtures.py` (Python, độc lập với Swift). Hai phía **PHẢI** chạy test encode/decode trên cùng bộ fixtures; `scripts/sync-wire-fixtures.sh` copy sang TTBaseUIKit và kiểm SHA (`--check` cho CI). Frame nén chỉ kiểm decode + vòng encode→decode, không so byte. Sửa file này mà đổi byte trên dây → sửa generator và tạo lại fixtures trong cùng commit. Cách dùng chi tiết: `FIXTURES.md`.

## 13. Thay đổi
| Ngày | Thay đổi |
|---|---|
| 2026-12-02 | v1 đầu tiên (task A1). So với 2-TECH_DESIGN §3: thêm `UNPAIRED_KEY`, phạm vi `seq` theo chiều/kênh, `originSeq` trong frame replay, `prevSessionId`/`resume.prev`, mọi frame có HMAC trên LAN/relay, cờ `chunk` + header chunk, lý do `badSession` |
| 2026-12-02 | A3: frame handshake (`hello`, `helloAck`, `pairRequest`, `pairResult`, `relayHello`, `bye` trước handshake) dùng `seq = 0`, không kiểm seq; frame khác bắt đầu từ 1. Fixtures 01–05, 06, 07, 08, 16 sinh lại |
| 2026-12-02 | A3: §3.2/§3.3 ghi rõ thứ tự replay → chunk → nén từng mảnh (khớp generator); không đổi byte trên dây |
| 2026-12-02 | B7: §2.1 Simulator thử dải port trước, port 0 chỉ khi hết dải và có rendezvous (thay "NÊN dùng port 0"). §2.2 ghi rõ một file mỗi tiến trình, xoá khi vào nền / `willTerminate`, thiết bị dọn file chết cùng `simUDID`. Không đổi byte trên dây |
| 2026-12-02 | B9: thêm §2.3 LAN (listener mọi interface, port 0, chỉ công bố qua Bonjour, điều kiện mở, khoá Info.plist). §8 ghi rõ nguồn URL relay, một socket chờ mỗi room, backoff quay số lại, thứ tự đóng. Không đổi byte trên dây |
