# Golden fixtures — cách dùng

Bản gốc: `fixtures/` (cạnh file này). Sinh bằng `scripts/gen-wire-fixtures.py` (Python stdlib, độc lập với code Swift). Copy sang TTBaseUIKit bằng `scripts/sync-wire-fixtures.sh` (đích `TTBaseUIKit/Tests/TTBaseUIKitTests/Fixtures/wire/`). **Không sửa tay** file trong `fixtures/`: sửa generator → chạy lại → sync, cùng một commit.

## File
- `<NN-tên>.bin` — đúng byte của một envelope trên dây.
- `<NN-tên>.json` — đầu vào và kết quả mong đợi:
  - `context.link`: `usb` | `lan` — quyết định type nào bắt buộc HMAC (PROTOCOL §6.3).
  - `context.key`: tên khoá trong `vectors.json → keys` (`none`, `unpaired`, `paired`, `session`, `sessionUnpaired`, `sessionMedia`).
  - `frame`: `type`, `flags` (đúng như trên dây), `seq`, và `payloadJson` (JSON gốc, trước replay/chunk/nén) hoặc `payloadHex`; thêm `replay{originSessionId, originSeq}` hoặc `chunk{chunkId, index}` nếu có.
  - `expect`: `"ok"` hoặc `{"error": "<mã>"}`.
  - `encodeExact`: `true` → encode từ `frame` phải ra **đúng từng byte** `.bin`. `false` (frame nén) → chỉ kiểm decode, và encode rồi decode lại ra cùng payload (zlib của Apple và Python có thể ra byte nén khác nhau).
- `vectors.json` — khoá cố định, HKDF, varint (hợp lệ + lỗi), room relay, URI ghép QR.
- `MANIFEST.sha256` — SHA-256 mọi file trên.

## Mã lỗi decoder phải trả
`reservedFlags` (bit 5–7 khác 0, hoặc `lastChunk` không có `chunk`) · `nonCanonicalVarint` · `varintOverflow` · `lengthMismatch` (thừa/thiếu byte) · `hmacRequired` · `badHmac`.

## Test hai phía phải chạy
1. Mỗi `.json` `expect: ok`: decode `.bin` với khoá + link đã cho → type/flags/seq/payload khớp; `encodeExact` → encode khớp byte.
2. Mỗi `.json` có `error`: decode ra đúng mã lỗi.
3. `vectors.json`: HKDF, varint, room, URI.
4. JSON: so sánh sau khi parse (không so chuỗi), trừ khi `encodeExact` — lúc đó bộ encode JSON phải ra đúng `sortedKeys`, không khoảng trắng, không escape `/`, UTF-8 thô.

Đã đối chiếu 2026-12-02: HKDF, `UNPAIRED_KEY`, HMAC của `02-hello-paired`, inflate `13-consoleLog-deflate` bằng CryptoKit + `COMPRESSION_ZLIB` đều khớp.
