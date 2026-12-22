#!/usr/bin/env bash
set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MKBOOTIMG_DIR="${SCRIPT_DIR}/mkbootimg"

AVBTOOL_CMD=()
if [ -f "${SCRIPT_DIR}/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "${SCRIPT_DIR}/avb/avbtool.py")
fi

OUTPUT_IMG="${1:-vendor_boot_new.img}"
WORK_DIR="${2:-work_vendor_ramdisk}"

if [ ! -d "$WORK_DIR/ramdisk_root" ]; then
    echo "Error: Directory '$WORK_DIR/ramdisk_root' does not exist."
    echo "Usage: $0 [path/to/new_vendor_boot.img] [work_dir]"
    exit 1
fi

if [ ! -f "$WORK_DIR/mkbootimg_args.txt" ]; then
    echo "Error: '$WORK_DIR/mkbootimg_args.txt' not found."
    exit 1
fi

COMPRESSION="lz4"
if [ -f "$WORK_DIR/compression_format.txt" ]; then
    COMPRESSION=$(cat "$WORK_DIR/compression_format.txt")
fi

case "$WORK_DIR" in
    /*) CPIO_FILE="$WORK_DIR/vendor_ramdisk_new.cpio" ;;
    *)  CPIO_FILE="$(pwd)/$WORK_DIR/vendor_ramdisk_new.cpio" ;;
esac
REPACKED_RAMDISK="$WORK_DIR/extracted_img/vendor_ramdisk"

echo "==> Step 1: Packing $WORK_DIR/ramdisk_root into CPIO archive..."
rm -f "$CPIO_FILE"
(
    cd "$WORK_DIR/ramdisk_root"
    # Ensure all directories have traverse permissions before running find
    chmod -R u+rwX . 2>/dev/null || true
    find . ! -name "." | LC_ALL=C sort | cpio -o -H newc -R 0:0 > "$CPIO_FILE"
)

echo "==> Step 2: Compressing ramdisk using $COMPRESSION..."
if [ "$COMPRESSION" = "lz4" ]; then
    python3 "$SCRIPT_DIR/lz4_legacy.py" -c "$CPIO_FILE" "$REPACKED_RAMDISK" 9
elif [ "$COMPRESSION" = "gzip" ]; then
    gzip -9 -n -c "$CPIO_FILE" > "$REPACKED_RAMDISK"
elif [ "$COMPRESSION" = "xz" ]; then
    xz --check=crc32 --lzma2=dict=32MiB -c "$CPIO_FILE" > "$REPACKED_RAMDISK"
elif [ "$COMPRESSION" = "zstd" ]; then
    zstd -19 -c "$CPIO_FILE" > "$REPACKED_RAMDISK"
elif [ "$COMPRESSION" = "none" ]; then
    cp "$CPIO_FILE" "$REPACKED_RAMDISK"
else
    echo "Unknown compression '$COMPRESSION', defaulting to lz4 legacy..."
    python3 "$SCRIPT_DIR/lz4_legacy.py" -c "$CPIO_FILE" "$REPACKED_RAMDISK" 9
fi

rm -f "$CPIO_FILE"

echo "==> Step 3: Rebuilding vendor boot image with mkbootimg.py..."
python3 -c "
import shlex, subprocess, sys

with open('$WORK_DIR/mkbootimg_args.txt') as f:
    args_str = f.read().strip()

args = shlex.split(args_str)
cmd = ['python3', '$MKBOOTIMG_DIR/mkbootimg.py', '--vendor_boot', '$OUTPUT_IMG'] + args
res = subprocess.run(cmd)
sys.exit(res.returncode)
"

echo ""
echo "==> Step 4: Checking AVB footer signing..."
if [ -f "$WORK_DIR/avb_params.env" ] && [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    echo "    Re-applying AVB footer using saved parameters..."
    python3 -c "
import subprocess, re, sys

avbtool_cmd = sys.argv[1:]

params = {}
props = []
with open('$WORK_DIR/avb_params.env') as f:
    for line in f:
        line = line.strip()
        if not line or line.startswith('#'): continue
        if line.startswith('PROP_'):
            k, v = line[5:].split('=', 1)
            props.append((k, v))
        elif '=' in line:
            k, v = line.split('=', 1)
            params[k] = v

part_size = params.get('PARTITION_SIZE', '67108864')
part_name = params.get('PARTITION_NAME', 'vendor_boot')
algo = params.get('ALGORITHM', 'NONE')
hash_algo = params.get('HASH_ALGORITHM', 'sha256')

cmd = avbtool_cmd + [
    'add_hash_footer',
    '--image', '$OUTPUT_IMG',
    '--partition_size', part_size,
    '--partition_name', part_name,
    '--algorithm', algo,
    '--hash_algorithm', hash_algo,
]
for k, v in props:
    cmd.extend(['--prop', f'{k}:{v}'])

print('Running:', ' '.join(cmd))
res = subprocess.run(cmd)
if res.returncode != 0:
    raise RuntimeError('avbtool failed to add hash footer')
" "${AVBTOOL_CMD[@]}"
fi

echo ""
echo "Successfully repacked vendor_boot image!"
echo "Output image: $OUTPUT_IMG"
ls -lh "$OUTPUT_IMG"
