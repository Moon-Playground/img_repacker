#!/usr/bin/env bash
set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

OUTPUT_IMG="${1:-dtbo_new.img}"
WORK_DIR="${2:-work_dtbo}"

if [ ! -d "$WORK_DIR/dts" ] && [ ! -d "$WORK_DIR/dtb" ]; then
    echo "Error: Neither '$WORK_DIR/dts' nor '$WORK_DIR/dtb' exists."
    echo "Usage: $0 [path/to/dtbo_new.img] [work_dir]"
    exit 1
fi

if [ ! -f "$WORK_DIR/dtbo.cfg" ]; then
    echo "Error: '$WORK_DIR/dtbo.cfg' not found."
    exit 1
fi

MKDTBOIMG_CMD=()
if [ -f "${SCRIPT_DIR}/libufdt/utils/src/mkdtboimg.py" ]; then
    MKDTBOIMG_CMD=(python3 "${SCRIPT_DIR}/libufdt/utils/src/mkdtboimg.py")
elif command -v mkdtboimg >/dev/null 2>&1; then
    MKDTBOIMG_CMD=(mkdtboimg)
else
    echo "Error: Required tool 'mkdtboimg' not found."
    exit 1
fi

if ! command -v dtc >/dev/null 2>&1; then
    echo "Error: Required tool 'dtc' not found in PATH."
    exit 1
fi

AVBTOOL_CMD=()
if [ -f "${SCRIPT_DIR}/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "${SCRIPT_DIR}/avb/avbtool.py")
elif command -v avbtool >/dev/null 2>&1; then
    AVBTOOL_CMD=(avbtool)
fi

mkdir -p "$WORK_DIR/dtb"

echo "==> Step 1: Checking DTS/DTB files..."
shopt -s nullglob
dts_files=()
if [ -d "$WORK_DIR/dts" ]; then
    dts_files=("$WORK_DIR"/dts/dtbo.*.dts)
fi
dtb_files=("$WORK_DIR"/dtb/dtbo.*)

if [ ${#dts_files[@]} -eq 0 ] && [ ${#dtb_files[@]} -eq 0 ]; then
    echo "Error: No .dts or .dtb files found in $WORK_DIR."
    exit 1
fi

for dts_file in "${dts_files[@]}"; do
    base="$(basename "$dts_file" .dts)"
    idx="${base#dtbo.}"
    dtb_file="$WORK_DIR/dtb/dtbo.${idx}"
    if [ ! -f "$dtb_file" ] || [ "$dts_file" -nt "$dtb_file" ]; then
        echo "    Compiling $dts_file -> $dtb_file"
        dtc -@ -I dts -O dtb -o "$dtb_file" "$dts_file"
    else
        echo "    Keeping existing $dtb_file (not older than $dts_file)"
    fi
done

echo "==> Step 2: Building $OUTPUT_IMG with mkdtboimg cfg_create..."
"${MKDTBOIMG_CMD[@]}" cfg_create "$OUTPUT_IMG" "$WORK_DIR/dtbo.cfg" -d "$WORK_DIR/dtb"

echo "==> Step 3: Checking AVB footer signing..."
if [ -f "$WORK_DIR/avb_params.env" ] && [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    echo "    Re-applying AVB footer using saved parameters..."
    python3 -c "
import subprocess

params = {}
props = []
with open('$WORK_DIR/avb_params.env') as f:
    for line in f:
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        if line.startswith('PROP_'):
            k, v = line[5:].split('=', 1)
            props.append((k, v))
        elif '=' in line:
            k, v = line.split('=', 1)
            params[k] = v

part_size = params.get('PARTITION_SIZE', '8388608')
part_name = params.get('PARTITION_NAME', 'dtbo')
algo = params.get('ALGORITHM', 'NONE')
hash_algo = params.get('HASH_ALGORITHM', 'sha256')

cmd = [
    $(printf "'%s', " "${AVBTOOL_CMD[@]}") 'add_hash_footer',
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
"
fi

echo ""
echo "Successfully repacked dtbo image!"
echo "Output image: $OUTPUT_IMG"
ls -lh "$OUTPUT_IMG"
