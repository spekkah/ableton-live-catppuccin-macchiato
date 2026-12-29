#!/bin/bash

set -euo pipefail

LIVE_APP="/Applications/Ableton Live 12 Suite.app"
LIVE_BIN="$LIVE_APP/Contents/MacOS/Live"

BACKUP_DIR="$HOME/Desktop/Ableton-Live-Backup"
BACKUP_BIN="$BACKUP_DIR/Live.orig"

if [[ ! -f "$LIVE_BIN" ]]; then
  echo "Error: Ableton Live executable not found at: $LIVE_BIN" >&2
  exit 1
fi

if pgrep -x "Live" >/dev/null 2>&1; then
  echo "Error: Ableton Live appears to be running. Quit Live before patching." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
PATCHED_BIN="$TMP_DIR/Live.patched"

if [[ -f "$BACKUP_BIN" ]]; then
  echo "Using existing backup: $BACKUP_BIN"
  SOURCE_BIN="$BACKUP_BIN"
  NEED_BACKUP=0
else
  SOURCE_BIN="$LIVE_BIN"
  NEED_BACKUP=1
fi

python3 - "$SOURCE_BIN" "$PATCHED_BIN" <<'PY'
import struct
import sys

orig_path, out_path = sys.argv[1], sys.argv[2]
with open(orig_path, "rb") as f:
    data = bytearray(f.read())

def fail(msg):
    raise SystemExit(f"Error: {msg}")

if len(data) < 8:
    fail("Input file is too small to be a Mach-O binary")

magic = struct.unpack(">I", data[:4])[0]
arm64_off = None
if magic == 0xCAFEBABE:
    for i in range(struct.unpack(">I", data[4:8])[0]):
        ct, _, off, _, _ = struct.unpack(">IIIII", data[8 + i * 20 : 28 + i * 20])
        if ct == 0x0100000C:
            arm64_off = off
            break
elif magic == 0xCAFEBABF:
    for i in range(struct.unpack(">I", data[4:8])[0]):
        ct, _, off, _, _, _ = struct.unpack(">IIQQII", data[8 + i * 32 : 40 + i * 32])
        if ct == 0x0100000C:
            arm64_off = off
            break
elif data[:4] == b"\xcf\xfa\xed\xfe":
    if struct.unpack_from("<I", data, 4)[0] == 0x0100000C:
        arm64_off = 0

if arm64_off is None:
    fail("ARM64 slice not found")

if data[arm64_off + 0x5385D30 : arm64_off + 0x5385D38] != bytes.fromhex("a694ffff29a5ffff"):
    fail("Unexpected color table bytes at 0x5385D30 (unsupported Live build or already patched)")
if data[arm64_off + 0x5385CE0 : arm64_off + 0x5385CF0] != bytes.fromhex("3151a9ff414f72ff6e2eccff3c3c3cff"):
    fail("Unexpected extra color bytes at 0x5385CE0 (unsupported Live build or already patched)")

def hex_to_rgb(h):
    h = h.lstrip("#")
    return tuple(int(h[i : i + 2], 16) for i in (0, 2, 4))

def mix(c1, c2, t):
    return tuple(round(a * (1 - t) + b * t) for a, b in zip(c1, c2))

def patch_movz_movk(buf, off, expect_low, expect_high, rgb):
    r, g, b = rgb
    z = struct.unpack_from("<I", buf, off)[0]
    if (z & 0x7FE00000) != 0x52800000 or ((z >> 5) & 0xFFFF) != expect_low:
        fail(f"Bad MOVZ at 0x{off:x}: 0x{z:08x}")
    rd = z & 0x1F
    hits = []
    for j in range(1, 4):
        k = struct.unpack_from("<I", buf, off + j * 4)[0]
        if (k & 0x7FE00000) == 0x72A00000 and (k & 0x1F) == rd and ((k >> 5) & 0xFFFF) == expect_high:
            hits.append((j, k))
    if len(hits) != 1:
        fail(f"Expected 1 MOVK after 0x{off:x}, got {hits}")
    j, k = hits[0]
    new_z = (z & 0xFFE0001F) | (((g << 8) | b) << 5)
    new_k = (k & 0xFFE0001F) | ((0xFF00 | r) << 5)
    struct.pack_into("<I", buf, off, new_z)
    struct.pack_into("<I", buf, off + j * 4, new_k)

accents = [
    "#ed8796",  # Red
    "#ee99a0",  # Maroon
    "#f5a97f",  # Peach
    "#eed49f",  # Yellow
    "#cad79a",  # Yellow/Green blend
    "#a6da95",  # Green
    "#8bd5ca",  # Teal
    "#91d7e3",  # Sky
    "#7dc4e4",  # Sapphire
    "#8aadf4",  # Blue
    "#b7bdf8",  # Lavender
    "#c6a0f6",  # Mauve
    "#f5bde6",  # Pink
]
neutrals = ["#cad3f5", "#b8c0e0", "#939ab7", "#6e738d", "#494d64"]

white = (255, 255, 255)
surface0 = hex_to_rgb("#363a4f")
base = hex_to_rgb("#24273a")

ui_rgb = []
for row in range(5):
    for col in range(14):
        if col == 13:
            rgb = hex_to_rgb(neutrals[row])
        else:
            c = hex_to_rgb(accents[col])
            if row == 0:
                rgb = mix(c, white, 0.28)
            elif row == 1:
                rgb = c
            elif row == 2:
                rgb = mix(c, surface0, 0.22)
            elif row == 3:
                rgb = mix(c, surface0, 0.42)
            else:
                rgb = mix(c, base, 0.52)
        ui_rgb.append(rgb)

data_extra = {
    57: 0x5385CE0,
    58: 0x5385CE4,
    68: 0x5385CE8,
    69: 0x5385CEC,
}

t_idx = 0
for ui_idx in range(70):
    r, g, b = ui_rgb[ui_idx]
    if ui_idx == 48:
        patch_movz_movk(data, arm64_off + 0x1828808, 0xC2BA, 0xFF88, (r, g, b))
    elif ui_idx == 59:
        patch_movz_movk(data, arm64_off + 0x182883C, 0xC300, 0xFFDB, (r, g, b))
    elif ui_idx in data_extra:
        off = arm64_off + data_extra[ui_idx]
        data[off : off + 4] = bytes((b, g, r, 0xFF))
    else:
        off = arm64_off + 0x5385D30 + t_idx * 4
        data[off : off + 4] = bytes((b, g, r, 0xFF))
        t_idx += 1

if t_idx != 64:
    fail(f"Expected 64 table entries, wrote {t_idx}")

with open(out_path, "wb") as f:
    f.write(data)

print("Patched all 70/70 slots cleanly")
PY

if [[ "$NEED_BACKUP" -eq 1 ]]; then
  mkdir -p "$BACKUP_DIR"
  cp -p "$LIVE_BIN" "$BACKUP_BIN"
  echo "Backed up original executable to: $BACKUP_BIN"
fi

sudo cp "$PATCHED_BIN" "$LIVE_BIN.tmp" && \
sudo chmod 755 "$LIVE_BIN.tmp" && \
sudo mv -f "$LIVE_BIN.tmp" "$LIVE_BIN" && \
sudo xattr -rc "$LIVE_APP" && \
sudo codesign --force --deep --sign - "$LIVE_APP"
