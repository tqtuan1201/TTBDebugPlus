#!/usr/bin/env bash
# Copy golden wire fixtures (bản gốc: TTBDebugPlus/source/Protocol/fixtures) sang TTBaseUIKit và kiểm SHA-256.
# Đồng thời copy codec Wire dùng chung (bản gốc: TTBDebugPlus/Services/Wire, trừ LivenessEvaluator chỉ có ở Mac)
# sang TTBaseUIKit/Sources/TTBaseUIKit/Support/DebugBridge/Wire — hai bên phải giống từng byte.
#   scripts/sync-wire-fixtures.sh           # kiểm nguồn → copy → kiểm đích
#   scripts/sync-wire-fixtures.sh --check   # chỉ kiểm (CI): nguồn khớp MANIFEST, đích giống nguồn
# Env: TTBASEUIKIT_DIR (mặc định ../../TTBaseUIKit tính từ source/)
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/Protocol/fixtures"
KIT="${TTBASEUIKIT_DIR:-$HERE/../../TTBaseUIKit}"
DST="$KIT/Tests/TTBaseUIKitTests/Fixtures/wire"
WIRE_SRC="$HERE/TTBDebugPlus/Services/Wire"
WIRE_DST="$KIT/Sources/TTBaseUIKit/Support/DebugBridge/Wire"
WIRE_FILES=(Varint MessageType SessionCrypto Envelope Payloads ResumeTracker SendScheduler)

check_wire() { local f bad=0
  for f in "${WIRE_FILES[@]}"; do
    cmp -s "$WIRE_SRC/$f.swift" "$WIRE_DST/$f.swift" || { echo "FAIL: Wire/$f.swift lệch giữa Mac và iOS" >&2; bad=1; }
  done
  [[ $bad == 0 ]] || { echo "Chạy sync-wire-fixtures.sh để copy bản Mac sang iOS" >&2; exit 1; }; }

verify() { (cd "$1" && shasum -a 256 -c --quiet MANIFEST.sha256) || { echo "FAIL: $1 không khớp MANIFEST.sha256" >&2; exit 1; }
  local listed actual
  listed="$(awk '{print $2}' "$1/MANIFEST.sha256" | sort)"
  actual="$(cd "$1" && ls | grep -v '^MANIFEST.sha256$' | sort)"
  [[ "$listed" == "$actual" ]] || { echo "FAIL: $1 có file thừa/thiếu so với MANIFEST" >&2; diff <(echo "$listed") <(echo "$actual") >&2; exit 1; }; }

[[ -d "$KIT" ]] || { echo "FAIL: không thấy TTBaseUIKit ở $KIT (đặt TTBASEUIKIT_DIR)" >&2; exit 1; }
python3 -I "$HERE/scripts/gen-wire-fixtures.py" --check >/dev/null || { echo "FAIL: fixtures lệch với gen-wire-fixtures.py — chạy lại generator" >&2; exit 1; }
verify "$SRC"

if [[ "${1:-}" == "--check" ]]; then
  [[ -d "$DST" ]] || { echo "FAIL: chưa có $DST" >&2; exit 1; }
  diff -rq "$SRC" "$DST" >/dev/null || { echo "FAIL: $DST khác nguồn — chạy sync-wire-fixtures.sh" >&2; exit 1; }
  verify "$DST"; check_wire
  echo "OK: fixtures khớp ($(wc -l < "$SRC/MANIFEST.sha256" | tr -d ' ') file), Wire khớp (${#WIRE_FILES[@]} file)"; exit 0
fi

mkdir -p "$DST"
rsync -a --delete "$SRC/" "$DST/"
verify "$DST"
mkdir -p "$WIRE_DST"
for f in "${WIRE_FILES[@]}"; do cp "$WIRE_SRC/$f.swift" "$WIRE_DST/$f.swift"; done
check_wire
echo "OK: đã sync Wire (${#WIRE_FILES[@]} file) và $(wc -l < "$SRC/MANIFEST.sha256" | tr -d ' ') file → $DST"
