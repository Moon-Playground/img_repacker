#!/usr/bin/env bash
set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MKBOOTIMG_DIR="${SCRIPT_DIR}/mkbootimg"

AVBTOOL_CMD=()
if [ -f "${SCRIPT_DIR}/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "${SCRIPT_DIR}/avb/avbtool.py")
fi

VENDOR_BOOT="${1:-vendor_boot.img}"
WORK_DIR="${2:-work_vendor_ramdisk}"

if [ ! -f "$VENDOR_BOOT" ]; then
    echo "Error: Image file '$VENDOR_BOOT' not found."
    echo "Usage: $0 [path/to/vendor_boot.img] [output_work_dir]"
    exit 1
fi

echo "==> Step 1: Unpacking $VENDOR_BOOT using unpack_bootimg..."
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/extracted_img"
mkdir -p "$WORK_DIR/ramdisk_root"

# Check and extract AVB footer metadata if present
if [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    if "${AVBTOOL_CMD[@]}" info_image --image "$VENDOR_BOOT" > "$WORK_DIR/avb_info.txt" 2>/dev/null; then
        echo "    Detected AVB footer on $VENDOR_BOOT. Saving AVB parameters..."
        python3 -c "
import sys, re

info = open('$WORK_DIR/avb_info.txt').read()
part_size_m = re.search(r'Image size:\s+(\d+)\s+bytes', info)
part_name_m = re.search(r'Partition Name:\s+(\S+)', info)
algo_m = re.search(r'Algorithm:\s+(\S+)', info)
hash_algo_m = re.search(r'Hash Algorithm:\s+(\S+)', info)

props = re.findall(r'Prop:\s+(\S+)\s+->\s+\x27([^\x27]*)\x27', info)

lines = []
if part_size_m:
    lines.append(f'PARTITION_SIZE={part_size_m.group(1)}')
if part_name_m:
    lines.append(f'PARTITION_NAME={part_name_m.group(1)}')
if algo_m:
    lines.append(f'ALGORITHM={algo_m.group(1)}')
if hash_algo_m:
    lines.append(f'HASH_ALGORITHM={hash_algo_m.group(1)}')
for k, v in props:
    lines.append(f'PROP_{k}={v}')

with open('$WORK_DIR/avb_params.env', 'w') as f:
    f.write('\n'.join(lines) + '\n')
"
    fi
fi

python3 "$MKBOOTIMG_DIR/unpack_bootimg.py" \
    --boot_img "$VENDOR_BOOT" \
    --out "$WORK_DIR/extracted_img" \
    --format mkbootimg > "$WORK_DIR/mkbootimg_args.txt"

RAMDISK_FILE="$WORK_DIR/extracted_img/vendor_ramdisk"

if [ ! -f "$RAMDISK_FILE" ]; then
    echo "Error: vendor_ramdisk was not extracted from $VENDOR_BOOT."
    exit 1
fi

echo "==> Step 2: Detecting ramdisk compression format..."
MAGIC=$(head -c 4 "$RAMDISK_FILE" | xxd -p 2>/dev/null || python3 -c "print(open('$RAMDISK_FILE', 'rb').read(4).hex())")

case "$WORK_DIR" in
    /*) CPIO_FILE="$WORK_DIR/vendor_ramdisk.cpio" ;;
    *)  CPIO_FILE="$(pwd)/$WORK_DIR/vendor_ramdisk.cpio" ;;
esac

if [ "$MAGIC" = "02214c18" ]; then
    echo "    Detected LZ4 legacy format ($MAGIC). Decompressing with lz4_legacy.py..."
    echo "lz4" > "$WORK_DIR/compression_format.txt"
    python3 "$SCRIPT_DIR/lz4_legacy.py" -d "$RAMDISK_FILE" "$CPIO_FILE"
elif [ "$MAGIC" = "1f8b0800" ] || [ "${MAGIC:0:4}" = "1f8b" ]; then
    echo "    Detected GZIP format. Decompressing with gzip..."
    echo "gzip" > "$WORK_DIR/compression_format.txt"
    gzip -dc "$RAMDISK_FILE" > "$CPIO_FILE"
elif [ "${MAGIC:0:6}" = "fd377a" ]; then
    echo "    Detected XZ format. Decompressing with xz..."
    echo "xz" > "$WORK_DIR/compression_format.txt"
    xz -dc "$RAMDISK_FILE" > "$CPIO_FILE"
elif [ "$MAGIC" = "28b52ffd" ]; then
    echo "    Detected Zstandard format. Decompressing with zstd..."
    echo "zstd" > "$WORK_DIR/compression_format.txt"
    zstd -dc "$RAMDISK_FILE" > "$CPIO_FILE"
elif [ "$MAGIC" = "30373037" ]; then
    echo "    Detected uncompressed CPIO archive."
    echo "none" > "$WORK_DIR/compression_format.txt"
    cp "$RAMDISK_FILE" "$CPIO_FILE"
else
    echo "    Warning: Unknown magic '$MAGIC', trying lz4_legacy decompression..."
    echo "lz4" > "$WORK_DIR/compression_format.txt"
    python3 "$SCRIPT_DIR/lz4_legacy.py" -d "$RAMDISK_FILE" "$CPIO_FILE"
fi

echo "==> Step 3: Extracting CPIO archive to $WORK_DIR/ramdisk_root..."
cd "$WORK_DIR/ramdisk_root"
cpio -idm --no-preserve-owner --no-absolute-filenames < "$CPIO_FILE" 2>/dev/null || cpio -idm --no-preserve-owner < "$CPIO_FILE"
# Ensure user can read/write and traverse all extracted directories
chmod -R u+rwX . 2>/dev/null || true
cd "$SCRIPT_DIR"

# Clean intermediate raw cpio to save space
rm -f "$CPIO_FILE"

echo ""
echo "Successfully unpacked vendor_ramdisk!"
echo "Extracted ramdisk contents are in: $WORK_DIR/ramdisk_root"
echo "You can now modify files inside '$WORK_DIR/ramdisk_root' and run:"
echo "  ./repack_vendor_ramdisk.sh [path/to/new_vendor_boot.img] [${WORK_DIR}]"
