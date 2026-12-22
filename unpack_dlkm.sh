#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

AVBTOOL_CMD=()
if [ -f "${SCRIPT_DIR}/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "${SCRIPT_DIR}/avb/avbtool.py")
elif command -v avbtool >/dev/null 2>&1; then
    AVBTOOL_CMD=(avbtool)
fi

DLKM_IMG="${1:-system_dlkm.img}"
WORK_DIR="${2:-work_dlkm}"

if [ ! -f "$DLKM_IMG" ]; then
    echo "Error: Image file '$DLKM_IMG' not found."
    echo "Usage: $0 [path/to/dlkm.img] [output_work_dir]"
    exit 1
fi

echo "==> Step 1: Reading image and AVB hashtree parameters..."
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/root"

# Check AVB info
ORIG_FS_SIZE=""
if [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    if "${AVBTOOL_CMD[@]}" info_image --image "$DLKM_IMG" > "$WORK_DIR/avb_info.txt" 2>/dev/null; then
        echo "    Detected AVB hashtree on $DLKM_IMG. Saving AVB parameters..."
        python3 -c "
import sys, re

info = open('$WORK_DIR/avb_info.txt').read()
part_size_m = re.search(r'Image size:\s+(\d+)\s+bytes', info)
orig_size_m = re.search(r'Image Size:\s+(\d+)\s+bytes', info)
part_name_m = re.search(r'Partition Name:\s+(\S+)', info)
hash_algo_m = re.search(r'Hash Algorithm:\s+(\S+)', info)
salt_m = re.search(r'Salt:\s+(\S+)', info)

props = re.findall(r'Prop:\s+(\S+)\s+->\s+\x27([^\x27]*)\x27', info)

lines = []
if part_size_m:
    lines.append(f'PARTITION_SIZE={part_size_m.group(1)}')
if orig_size_m:
    lines.append(f'ORIG_FS_SIZE={orig_size_m.group(1)}')
if part_name_m:
    lines.append(f'PARTITION_NAME={part_name_m.group(1)}')
if hash_algo_m:
    lines.append(f'HASH_ALGORITHM={hash_algo_m.group(1)}')
if salt_m:
    lines.append(f'SALT={salt_m.group(1)}')
for k, v in props:
    lines.append(f'PROP_{k}={v}')

with open('$WORK_DIR/avb_params.env', 'w') as f:
    f.write('\n'.join(lines) + '\n')
"
        if [ -f "$WORK_DIR/avb_params.env" ]; then
            ORIG_FS_SIZE=$(grep '^ORIG_FS_SIZE=' "$WORK_DIR/avb_params.env" | cut -d= -f2 || true)
        fi
    fi
fi

# Extract raw ext4 filesystem data if there was an AVB footer
RAW_FS="$WORK_DIR/raw_fs.img"
if [ -n "$ORIG_FS_SIZE" ] && [ "$ORIG_FS_SIZE" -gt 0 ]; then
    head -c "$ORIG_FS_SIZE" "$DLKM_IMG" > "$RAW_FS"
else
    cp "$DLKM_IMG" "$RAW_FS"
fi

echo "==> Step 2: Extracting ext4 filesystem to $WORK_DIR/root..."
7z x "$RAW_FS" -o"$WORK_DIR/root" -y >/dev/null

# Clean up lost+found if present
rm -rf "$WORK_DIR/root/lost+found"

# Ensure user permissions
chmod -R u+rwX "$WORK_DIR/root" 2>/dev/null || true

echo ""
echo "Successfully unpacked $DLKM_IMG!"
echo "Extracted files are in: $WORK_DIR/root"
echo "You can edit or replace .ko modules in '$WORK_DIR/root/lib/modules/' and run:"
echo "  ./repack_dlkm.sh [path/to/new_dlkm.img] [${WORK_DIR}]"

