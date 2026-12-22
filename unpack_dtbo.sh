#!/usr/bin/env bash
set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DTBO_IMG="${1:-dtbo.img}"
WORK_DIR="${2:-work_dtbo}"

if [ ! -f "$DTBO_IMG" ]; then
    echo "Error: Image file '$DTBO_IMG' not found."
    echo "Usage: $0 [path/to/dtbo.img] [output_work_dir]"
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

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/dtb"
mkdir -p "$WORK_DIR/dts"

echo "==> Step 1: Checking AVB footer on $DTBO_IMG..."
if [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    if "${AVBTOOL_CMD[@]}" info_image --image "$DTBO_IMG" > "$WORK_DIR/avb_info.txt" 2>/dev/null; then
        echo "    Detected AVB footer on $DTBO_IMG. Saving AVB parameters..."
        python3 -c "
import re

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
    else
        rm -f "$WORK_DIR/avb_info.txt"
        echo "    No AVB footer detected."
    fi
else
    echo "    avbtool not found; skipping AVB metadata extraction."
fi

echo "==> Step 2: Dumping $DTBO_IMG using mkdtboimg..."
"${MKDTBOIMG_CMD[@]}" dump "$DTBO_IMG" -b "$WORK_DIR/dtb/dtbo" > "$WORK_DIR/dtbo_dump.txt"

echo "==> Step 3: Generating $WORK_DIR/dtbo.cfg from dump metadata..."
python3 -c "
import re

dump_text = open('$WORK_DIR/dtbo_dump.txt').read()

header_m = re.search(r'dt_table_header:\s*(.*?)(?=dt_table_entry\[|\Z)', dump_text, re.S)
header_block = header_m.group(1) if header_m else ''

cfg_lines = []
page_size_m = re.search(r'page_size\s*=\s*(\d+)', header_block)
version_m = re.search(r'version\s*=\s*(\d+)', header_block)
if page_size_m:
    cfg_lines.append(f'  page_size={page_size_m.group(1)}')
if version_m:
    cfg_lines.append(f'  version={version_m.group(1)}')

entries = re.findall(r'dt_table_entry\[(\d+)\]:\s*(.*?)(?=dt_table_entry\[|\Z)', dump_text, re.S)
if not entries:
    raise SystemExit('Error: No dt_table_entry found in mkdtboimg dump output.')

for idx, body in entries:
    cfg_lines.append(f'dtbo.{idx}')
    for key in ('id', 'rev', 'flags', 'custom0', 'custom1', 'custom2', 'custom3'):
        # mkdtboimg dump prints custom[0]..custom[3]
        dump_key = rf'custom\[{key[-1]}\]' if key.startswith('custom') else key
        m = re.search(rf'{dump_key}\s*=\s*([0-9a-fA-Fx]+)', body)
        if m:
            val = m.group(1)
            if not val.startswith('0x'):
                val = f'0x{val}'
            cfg_lines.append(f'    {key}={val}')

with open('$WORK_DIR/dtbo.cfg', 'w') as f:
    f.write('\n'.join(cfg_lines) + '\n')
"

echo "==> Step 4: Decompiling DTB files to DTS in $WORK_DIR/dts..."
shopt -s nullglob
dtb_files=("$WORK_DIR"/dtb/dtbo.*)
if [ ${#dtb_files[@]} -eq 0 ]; then
    echo "Error: No DTB files were extracted to $WORK_DIR/dtb."
    exit 1
fi

for dtb_file in "${dtb_files[@]}"; do
    base="$(basename "$dtb_file")"
    idx="${base#dtbo.}"
    dtc -I dtb -O dts -o "$WORK_DIR/dts/dtbo.${idx}.dts" "$dtb_file"
    touch -r "$dtb_file" "$WORK_DIR/dts/dtbo.${idx}.dts"
done

echo ""
echo "Successfully unpacked $DTBO_IMG!"
echo "Extracted DTS files are in: $WORK_DIR/dts"
echo "You can now modify .dts files inside '$WORK_DIR/dts' and run:"
echo "  ./repack_dtbo.sh [path/to/dtbo_new.img] [${WORK_DIR}]"
