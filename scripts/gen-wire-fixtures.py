#!/usr/bin/env python3
"""Generate golden wire fixtures for TTBDebug Wire Protocol v1 (source/Protocol/PROTOCOL.md).

Independent reference encoder (Python stdlib only) so the Swift codecs on both sides
are checked against something they did not write themselves.

Usage:  python3 -I scripts/gen-wire-fixtures.py            # write fixtures
        python3 -I scripts/gen-wire-fixtures.py --check    # regenerate in memory, diff vs disk (exit 1 on drift)
"""
import hashlib, hmac, json, os, struct, sys, uuid, zlib

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Protocol", "fixtures")

# ---- fixed inputs -------------------------------------------------------------
SECRET     = bytes(range(32))                       # pairingSecret 000102…1f
NONCE_M    = bytes(range(0xA0, 0xB0))
NONCE_D    = bytes(range(0xB0, 0xC0))
MAC_ID     = "11111111-2222-3333-4444-555555555555"
DEVICE_ID  = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
SESSION_ID = "9F2C0000-0000-4000-8000-0000000000A1"
PREV_SID   = "9F2C0000-0000-4000-8000-0000000000A0"
TS         = 1796196754413
UNPAIRED_KEY = hashlib.sha256(b"ttbdebug/v1/unpaired").digest()

F_DEFLATE, F_HMAC, F_REPLAY, F_CHUNK, F_LAST = 1, 2, 4, 8, 16

# ---- primitives ---------------------------------------------------------------
def varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F; n >>= 7
        if n: out.append(b | 0x80)
        else: out.append(b); return bytes(out)

def hkdf(ikm, salt, info, length=32):
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    okm, t, i = b"", b"", 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest(); okm += t; i += 1
    return okm[:length]

def session_key(k0, channel):
    return hkdf(k0, NONCE_M + NONCE_D, ("ttbdebug/v1/" + channel).encode())

def jbytes(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

def deflate(data):
    c = zlib.compressobj(6, zlib.DEFLATED, -15)
    return c.compress(data) + c.flush()

def envelope(t, flags, seq, payload, key=None):
    body = bytes([t, flags]) + varint(seq) + varint(len(payload)) + payload
    if flags & F_HMAC:
        body += hmac.new(key, body, hashlib.sha256).digest()
    return body

KEYS = {
    "none": None,
    "unpaired": UNPAIRED_KEY,
    "paired": SECRET,
    "session": session_key(SECRET, "control"),
    "sessionUnpaired": session_key(UNPAIRED_KEY, "control"),
    "sessionMedia": session_key(SECRET, "media"),
}

# ---- fixtures -----------------------------------------------------------------
fixtures = []   # (name, meta, bytes)

def add(name, desc, t, flags, seq, *, key="none", link="usb", payload_json=None, payload_hex=None,
        replay=None, chunk=None, compress=False, expect="ok", encode_exact=True, mutate=None):
    if payload_json is not None:
        raw = jbytes(payload_json)
    else:
        raw = bytes.fromhex(payload_hex)
    wire = raw
    if replay:
        wire = uuid.UUID(replay["originSessionId"]).bytes + struct.pack(">Q", replay["originSeq"]) + wire
    if chunk:
        wire = struct.pack(">QI", chunk["chunkId"], chunk["index"]) + wire
    if compress:
        wire = deflate(wire); flags |= F_DEFLATE
    data = envelope(t, flags, seq, wire, KEYS[key])
    if mutate: data = mutate(data)
    meta = {"name": name, "description": desc,
            "context": {"link": link, "key": key},
            "frame": {"type": t, "flags": flags, "seq": seq},
            "expect": expect, "encodeExact": encode_exact and expect == "ok"}
    if payload_json is not None: meta["frame"]["payloadJson"] = payload_json
    else: meta["frame"]["payloadHex"] = payload_hex
    if replay: meta["frame"]["replay"] = replay
    if chunk: meta["frame"]["chunk"] = chunk
    fixtures.append((name, meta, data))

hello = {"channel": "control", "macId": MAC_ID, "macName": "Dev-MacBook-Pro",
         "nonceM": __import__("base64").b64encode(NONCE_M).decode(), "protoVer": 1, "ts": TS}
b64 = __import__("base64").b64encode
helloAck = {"appInfo": {"build": "42", "bundleId": "vn.example.app", "version": "3.0.0"},
            "deviceId": DEVICE_ID, "deviceName": "iPhone của Tuấn", "isSimulator": False,
            "model": "iPhone18,2", "nonceD": b64(NONCE_D).decode(), "osVersion": "27.0",
            "pid": 20648, "sessionId": SESSION_ID}

# handshake
add("01-hello-unpaired", "hello signed with UNPAIRED_KEY (first contact)", 0x01, F_HMAC, 0, key="unpaired", payload_json=hello)
add("02-hello-paired", "hello signed with pairingSecret", 0x01, F_HMAC, 0, key="paired", payload_json=hello)
add("03-helloAck-paired", "helloAck signed with pairingSecret, contains UTF-8 device name", 0x02, F_HMAC, 0, key="paired", payload_json=helloAck)
add("04-helloAck-needsPair", "helloAck asking to pair (USB)", 0x02, F_HMAC, 0, key="unpaired",
    payload_json=dict(helloAck, needsPair=True))
add("05-resume-with-prev", "resume carrying previous-run progress", 0x03, F_HMAC, 1, key="session",
    payload_json={"lastSeqReceived": 18201, "prev": {"lastSeqReceived": 930, "sessionId": PREV_SID}, "sessionId": SESSION_ID})
add("06-ack", "ack lastSeq=18201 (varint payload)", 0x04, F_HMAC, 2, key="session", payload_hex=varint(18201).hex())
add("07-pairRequest", "pairRequest over USB, signed with sessionKey derived from UNPAIRED_KEY", 0x40, F_HMAC, 0, key="sessionUnpaired",
    payload_json={"macId": MAC_ID, "macName": "Dev-MacBook-Pro", "secret": b64(SECRET).decode()})
add("08-bye-busy", "bye busy signed with K0", 0x08, F_HMAC, 0, key="paired", payload_json={"reason": "busy"})
# liveness / data
add("10-heartbeat", "heartbeat, no HMAC on USB", 0x05, 0, 18202, payload_json={"appState": "active", "mainLagMs": 3, "t": TS})
add("11-heartbeat-lan", "heartbeat over LAN carries HMAC", 0x05, F_HMAC, 18202, key="session", link="lan",
    payload_json={"appState": "background", "mainLagMs": 0, "t": TS})
add("12-consoleLog-batch", "two console records, UTF-8 message", 0x10, 0, 300,
    payload_json=[{"category": "net", "level": "info", "message": "Đăng nhập thành công", "subsystem": "vn.example.app", "ts": TS},
                  {"file": "LoginVM.swift", "level": "error", "line": 88, "message": "timeout / retry", "ts": TS + 1}])
big = [{"level": "debug", "message": "line %04d lorem ipsum dolor sit amet" % i, "ts": TS + i} for i in range(120)]
add("13-consoleLog-deflate", "payload > 4096 bytes → raw deflate. Encode test: compare after inflate", 0x10, 0, 301,
    payload_json=big, compress=True, encode_exact=False)
add("14-apiLog", "apiLog with base64 bodies and URL containing slashes", 0x11, 0, 302,
    payload_json={"durationMs": 231, "id": "C0FFEE00-0000-4000-8000-000000000001", "method": "POST",
                  "reqBody": b64(b'{"u":"a"}').decode(), "reqHeaders": {"Content-Type": "application/json"},
                  "resBody": b64(b'{"ok":true}').decode(), "resHeaders": {"Content-Length": "11"},
                  "status": 200, "truncated": False, "ts": TS, "url": "https://api.example.com/v1/login?x=1"})
add("15-perfMetrics", "perf metrics with fractional cpu", 0x12, 0, 303, payload_json={"cpu": 12.5, "fps": 60, "memMB": 184, "threads": 23, "ts": TS})
add("16-command-setAppearance", "command signed with sessionKey", 0x20, F_HMAC, 3, key="session",
    payload_json={"args": {"style": "dark"}, "id": "C0FFEE00-0000-4000-8000-000000000002", "name": "setAppearance"})
add("17-commandResult", "commandResult ok", 0x21, F_HMAC, 304, key="session",
    payload_json={"id": "C0FFEE00-0000-4000-8000-000000000002", "ok": True})
# media
shot_id = uuid.UUID("C0FFEE00-0000-4000-8000-000000000003").bytes
add("20-screenshotChunk", "media frame: id + w/h + tiny JPEG, never compressed", 0x31, 0, 1,
    payload_hex=(shot_id + struct.pack(">HH", 390, 844) + bytes.fromhex("ffd8ffe000104a46494600ffd9")).hex())
# replay / chunk
add("30-replay-consoleLog", "replay of a record from the previous run", 0x10, F_REPLAY, 18210,
    payload_json=[{"level": "fault", "message": "crash before exit", "ts": TS - 5000}],
    replay={"originSessionId": PREV_SID, "originSeq": 931})
add("31-chunk-0", "first chunk (chunkId 7, index 0)", 0x11, F_CHUNK, 400, payload_hex="7b2261223a", chunk={"chunkId": 7, "index": 0})
add("32-chunk-1-last", "last chunk; concatenated data of 31+32 = {\"a\":1}", 0x11, F_CHUNK | F_LAST, 401, payload_hex="317d", chunk={"chunkId": 7, "index": 1})
# negative
def flip_last(d): return d[:-1] + bytes([d[-1] ^ 1])
add("90-bad-hmac", "last HMAC byte flipped", 0x20, F_HMAC, 4, key="session",
    payload_json={"id": "C0FFEE00-0000-4000-8000-000000000002", "name": "ping"}, expect={"error": "badHmac"}, mutate=flip_last)
add("91-hmac-required", "command without HMAC on USB", 0x20, 0, 4,
    payload_json={"id": "C0FFEE00-0000-4000-8000-000000000002", "name": "ping"}, expect={"error": "hmacRequired"})
add("92-reserved-flags", "flags bit5 set", 0x05, 0x20, 5, payload_json={"appState": "active", "mainLagMs": 0, "t": TS}, expect={"error": "reservedFlags"})
add("93-noncanonical-varint", "seq encoded as 0x81 0x00 (2 bytes for value 1)", 0x05, 0, 1,
    payload_json={"appState": "active", "mainLagMs": 0, "t": TS}, expect={"error": "nonCanonicalVarint"},
    mutate=lambda d: d[:2] + b"\x81\x00" + d[3:])
add("94-length-mismatch", "one extra trailing byte", 0x05, 0, 6, payload_json={"appState": "active", "mainLagMs": 0, "t": TS},
    expect={"error": "lengthMismatch"}, mutate=lambda d: d + b"\x00")
add("95-truncated", "payload cut short", 0x05, 0, 7, payload_json={"appState": "active", "mainLagMs": 0, "t": TS},
    expect={"error": "lengthMismatch"}, mutate=lambda d: d[:-3])
add("96-lastChunk-without-chunk", "bit4 set without bit3", 0x11, F_LAST, 8, payload_hex="00", expect={"error": "reservedFlags"})
add("97-hmac-required-lan", "heartbeat without HMAC over LAN", 0x05, 0, 9, link="lan",
    payload_json={"appState": "active", "mainLagMs": 0, "t": TS}, expect={"error": "hmacRequired"})

# ---- vectors ------------------------------------------------------------------
vectors = {
    "inputs": {"secretHex": SECRET.hex(), "nonceMHex": NONCE_M.hex(), "nonceDHex": NONCE_D.hex(),
               "macId": MAC_ID, "deviceId": DEVICE_ID, "sessionId": SESSION_ID, "ts": TS},
    "keys": {k: (v.hex() if v else None) for k, v in KEYS.items()},
    "hkdf": [{"ikmHex": SECRET.hex(), "saltHex": (NONCE_M + NONCE_D).hex(), "info": "ttbdebug/v1/control", "okmHex": KEYS["session"].hex()},
             {"ikmHex": SECRET.hex(), "saltHex": (NONCE_M + NONCE_D).hex(), "info": "ttbdebug/v1/media", "okmHex": KEYS["sessionMedia"].hex()}],
    "varint": [{"value": v, "hex": varint(v).hex()} for v in [0, 1, 127, 128, 300, 16383, 16384, 18201, 2**32, 2**63, 2**64 - 1]],
    "varintInvalid": [{"hex": "8000", "error": "nonCanonicalVarint"}, {"hex": "ffffffffffffffffff02", "error": "varintOverflow"},
                      {"hex": "80", "error": "lengthMismatch"}],
    "relayRoom": {"secretHex": SECRET.hex(), "room": hmac.new(SECRET, b"ttbdebug/v1/room", hashlib.sha256).digest()[:16].hex()},
    "pairURI": {"uri": "ttbdebug://pair?v=1&m=%s&n=Dev%%20MacBook&s=%s&e=%d&r=wss%%3A%%2F%%2Frelay.example.com%%2Fws" % (
                    MAC_ID, __import__("base64").urlsafe_b64encode(SECRET).decode().rstrip("="), TS // 1000 + 300),
                "macId": MAC_ID, "macName": "Dev MacBook", "secretHex": SECRET.hex(), "expiresAt": TS // 1000 + 300,
                "relay": "wss://relay.example.com/ws"},
}

# ---- write --------------------------------------------------------------------
def render():
    files = {}
    for name, meta, data in fixtures:
        files[name + ".bin"] = data
        files[name + ".json"] = (json.dumps(meta, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode()
    files["vectors.json"] = (json.dumps(vectors, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode()
    manifest = "".join("%s  %s\n" % (hashlib.sha256(files[n]).hexdigest(), n) for n in sorted(files))
    files["MANIFEST.sha256"] = manifest.encode()
    return files

def main():
    files = render()
    if "--check" in sys.argv:
        drift = [n for n, b in files.items() if not os.path.exists(os.path.join(ROOT, n)) or open(os.path.join(ROOT, n), "rb").read() != b]
        print("drift:", drift if drift else "none"); sys.exit(1 if drift else 0)
    os.makedirs(ROOT, exist_ok=True)
    for n in os.listdir(ROOT):
        if n.endswith((".bin", ".json")) and n not in files: os.remove(os.path.join(ROOT, n))
    for n, b in files.items():
        with open(os.path.join(ROOT, n), "wb") as f: f.write(b)
    print("wrote %d files to %s" % (len(files), os.path.normpath(ROOT)))

main()
