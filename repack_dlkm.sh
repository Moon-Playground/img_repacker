#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

AVBTOOL_CMD=()
if [ -f "${SCRIPT_DIR}/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "${SCRIPT_DIR}/avb/avbtool.py")
elif command -v avbtool >/dev/null 2>&1; then
    AVBTOOL_CMD=(avbtool)
fi

OUTPUT_IMG="${1:-vendor_dlkm_new.img}"
WORK_DIR="${2:-work_dlkm}"
REQUESTED_SIZE="${3:-auto}"

if [ ! -d "$WORK_DIR/root" ]; then
    echo "Error: Directory '$WORK_DIR/root' does not exist."
    echo "Usage: $0 [path/to/new_dlkm.img] [work_dir] [size_in_mb_or_auto]"
    echo "Examples:"
    echo "  $0 vendor_dlkm_new.img work_vendor_dlkm          # Auto size (expands if needed)"
    echo "  $0 vendor_dlkm_new.img work_vendor_dlkm 64M      # Explicit 64MB partition"
    echo "  $0 vendor_dlkm_new.img work_vendor_dlkm fixed    # Keep exact original partition size"
    exit 1
fi

if [ ! -f "$WORK_DIR/raw_fs.img" ]; then
    echo "Error: '$WORK_DIR/raw_fs.img' not found."
    exit 1
fi

RAW_REPACK="$WORK_DIR/raw_fs_repack.img"
cp "$WORK_DIR/raw_fs.img" "$RAW_REPACK"

echo "==> Step 1: Analyzing filesystem capacity and changes..."
python3 -c "
import os, sys, subprocess, hashlib, shutil

root_dir = os.path.abspath('$WORK_DIR/root')
fs_img = os.path.abspath('$RAW_REPACK')
ref_dir = os.path.abspath('$WORK_DIR/ref_clean')
requested_size = '$REQUESTED_SIZE'.strip().lower()

# 1. Clean reference extraction from pristine raw_fs.img
avbtool_cmd = sys.argv[1:]

if os.path.exists(ref_dir):
    shutil.rmtree(ref_dir)
os.makedirs(ref_dir, exist_ok=True)
subprocess.run(['7z', 'x', '$WORK_DIR/raw_fs.img', f'-o{ref_dir}', '-y'], stdout=subprocess.DEVNULL)
shutil.rmtree(os.path.join(ref_dir, 'lost+found'), ignore_errors=True)

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()

# 2. Collect changed / added / deleted files
changed_files = []
for dirpath, dirnames, filenames in os.walk(root_dir):
    for f in filenames:
        host_p = os.path.join(dirpath, f)
        rel = os.path.relpath(host_p, root_dir)
        ref_p = os.path.join(ref_dir, rel)
        if not os.path.exists(ref_p) or sha256_file(host_p) != sha256_file(ref_p):
            changed_files.append((host_p, '/' + rel))

deleted_files = []
for dirpath, dirnames, filenames in os.walk(ref_dir):
    for f in filenames:
        ref_p = os.path.join(dirpath, f)
        rel = os.path.relpath(ref_p, ref_dir)
        host_p = os.path.join(root_dir, rel)
        if not os.path.exists(host_p):
            deleted_files.append('/' + rel)

avbtool_cmd = sys.argv[1:]

if os.path.exists(ref_dir):
    shutil.rmtree(ref_dir)

# Read original partition parameters
avb_params = {}
if os.path.exists('$WORK_DIR/avb_params.env'):
    with open('$WORK_DIR/avb_params.env') as f:
        for line in f:
            line = line.strip()
            if '=' in line and not line.startswith('#'):
                k, v = line.split('=', 1)
                avb_params[k] = v

orig_part_size = int(avb_params.get('PARTITION_SIZE', os.path.getsize(fs_img)))
cur_fs_size = os.path.getsize(fs_img)

# Query current free space
p_tune = subprocess.run(['tune2fs', '-l', fs_img], capture_output=True, text=True, check=True)
free_blocks = 0
block_size = 4096
for line in p_tune.stdout.splitlines():
    if 'Free blocks:' in line:
        free_blocks = int(line.split(':')[1].strip())
    elif 'Block size:' in line:
        block_size = int(line.split(':')[1].strip())
cur_free_bytes = free_blocks * block_size

total_root_size = sum(os.path.getsize(os.path.join(dp, f)) for dp, dn, fn in os.walk(root_dir) for f in fn)
net_change = sum(os.path.getsize(hp) for hp, _ in changed_files)
print(f'    Current fs size: {cur_fs_size / 1024 / 1024:.2f} MB, Free space: {cur_free_bytes / 1024:.1f} KB')
print(f'    Total files in root: {total_root_size / 1024 / 1024:.2f} MB')

# Determine target partition size
target_part_size = orig_part_size
needs_resize = False

if requested_size == 'fixed':
    target_part_size = orig_part_size
elif requested_size != 'auto':
    # Explicit size like 64M, 128M, or integer bytes
    if requested_size.endswith('m') or requested_size.endswith('mb'):
        mb = float(requested_size.rstrip('m').rstrip('b'))
        target_part_size = int(mb * 1024 * 1024)
    elif requested_size.endswith('g') or requested_size.endswith('gb'):
        gb = float(requested_size.rstrip('g').rstrip('b'))
        target_part_size = int(gb * 1024 * 1024 * 1024)
    else:
        target_part_size = int(requested_size)
    needs_resize = (target_part_size != orig_part_size)
else:
    # Auto: Check if changed files exceed current free space (with 4MB buffer)
    if net_change > (cur_free_bytes - 4 * 1024 * 1024):
        # Calculate dynamic size with 16MB free headroom
        min_fs_needed = total_root_size + 16 * 1024 * 1024
        # Align to 4MB
        target_fs_bytes = ((int(min_fs_needed) + 4 * 1024 * 1024 - 1) // (4 * 1024 * 1024)) * (4 * 1024 * 1024)

        # Iteratively find partition size P whose calc_max_image_size >= target_fs_bytes
        p_cand = target_fs_bytes
        while True:
            max_fs = int(subprocess.check_output(avbtool_cmd + ['add_hashtree_footer', '--calc_max_image_size', '--partition_size', str(p_cand), '--do_not_generate_fec']).decode().strip())
            if max_fs >= target_fs_bytes:
                target_part_size = p_cand
                break
            p_cand += 4096 * 256
        needs_resize = True

# Save target partition size for Step 2
with open('$WORK_DIR/repack_target_size.env', 'w') as f:
    f.write(f'TARGET_PARTITION_SIZE={target_part_size}\n')

if not changed_files and not deleted_files and not needs_resize:
    print('    No changes detected and size is unchanged. Preserving pristine raw ext4 image.')
    sys.exit(0)

# 3. Perform resize if needed
if needs_resize:
    print(f'    Dynamic resize: Expanding partition to {target_part_size / 1024 / 1024:.2f} MB...')
    max_fs = int(subprocess.check_output(avbtool_cmd + ['add_hashtree_footer', '--calc_max_image_size', '--partition_size', str(target_part_size), '--do_not_generate_fec']).decode().strip())
    with open(fs_img, 'a') as f:
        f.truncate(max_fs)
    subprocess.run(['resize2fs', fs_img], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(['fsck.ext4', '-fy', fs_img], check=False, stdout=subprocess.DEVNULL)

# 4. Write changed files and set SELinux labels
if changed_files or deleted_files:
    print(f'    Applying {len(changed_files)} changed/added files, {len(deleted_files)} deletions...')
    cmds = []
    for d_path in deleted_files:
        cmds.append(f'rm {d_path}')

    for host_file, img_path in changed_files:
        if img_path.startswith('/etc/'):
            label = 'u:object_r:vendor_configs_file:s0'
        elif 'system_dlkm' in '$OUTPUT_IMG' or 'system_dlkm' in '$WORK_DIR':
            label = 'u:object_r:system_dlkm_file:s0'
        else:
            label = 'u:object_r:vendor_file:s0'

        cmds.append(f'rm {img_path}')
        cmds.append(f'write {host_file} {img_path}')
        cmds.append(f'ea_set {img_path} security.selinux {label}')

    batch_file = '$WORK_DIR/debugfs_cmds.txt'
    with open(batch_file, 'w') as bf:
        bf.write('\n'.join(cmds) + '\n')

    subprocess.run(['debugfs', '-w', '-f', batch_file, fs_img], check=True)
    subprocess.run(['fsck.ext4', '-fy', fs_img], check=False, stdout=subprocess.DEVNULL)

    # Integrity verification
    print('    Verifying integrity of written files...')
    failed_writes = []
    for host_file, img_path in changed_files:
        dump_p = f'$WORK_DIR/_verify_dump.tmp'
        subprocess.run(['debugfs', '-R', f'dump {img_path} {dump_p}', fs_img], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not os.path.exists(dump_p) or sha256_file(host_file) != sha256_file(dump_p):
            failed_writes.append(img_path)
        if os.path.exists(dump_p):
            os.remove(dump_p)

    if failed_writes:
        print(f'ERROR: File corruption detected during debugfs write for: {failed_writes}')
        print('Filesystem may still be out of space. Try specifying a larger partition size (e.g. 64M).')
        sys.exit(1)
    print('    All file writes verified: 100% byte integrity confirmed!')
" "${AVBTOOL_CMD[@]}"

cp "$RAW_REPACK" "$OUTPUT_IMG"

echo "==> Step 2: Applying AVB hashtree footer..."
if [ -f "$WORK_DIR/avb_params.env" ] && [ ${#AVBTOOL_CMD[@]} -gt 0 ]; then
    python3 -c "
import subprocess, os, sys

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

target_part_size = None
if os.path.exists('$WORK_DIR/repack_target_size.env'):
    with open('$WORK_DIR/repack_target_size.env') as f:
        for line in f:
            if line.startswith('TARGET_PARTITION_SIZE='):
                target_part_size = line.strip().split('=')[1]

part_size = target_part_size or params.get('PARTITION_SIZE')
part_name = params.get('PARTITION_NAME', 'vendor_dlkm')
hash_algo = params.get('HASH_ALGORITHM', 'sha1')
salt = params.get('SALT')

if part_size and part_name:
    cmd = avbtool_cmd + [
        'add_hashtree_footer',
        '--image', '$OUTPUT_IMG',
        '--partition_size', str(part_size),
        '--partition_name', part_name,
        '--hash_algorithm', hash_algo,
        '--do_not_generate_fec',
    ]
    if salt:
        cmd.extend(['--salt', salt])
    for k, v in props:
        cmd.extend(['--prop', f'{k}:{v}'])

    print('Running avbtool add_hashtree_footer with partition size:', part_size, f'({int(part_size)/1024/1024:.2f} MB)')
    res = subprocess.run(cmd)
    if res.returncode != 0:
        raise RuntimeError('avbtool failed to add hashtree footer')
" "${AVBTOOL_CMD[@]}"
fi

echo ""
echo "Successfully repacked DLKM image!"
echo "Output image: $OUTPUT_IMG"
ls -lh "$OUTPUT_IMG"
