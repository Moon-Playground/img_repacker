#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Setting up Android Image Unpack/Repack Tools..."
echo ""

# ---------------------------------------------------------------------------
# 1. Detect Package Manager
# ---------------------------------------------------------------------------
PKG_MANAGER=""
if command -v dnf > /dev/null 2>&1; then
    PKG_MANAGER="dnf"
elif command -v apt-get > /dev/null 2>&1; then
    PKG_MANAGER="apt"
elif command -v pacman > /dev/null 2>&1; then
    PKG_MANAGER="pacman"
fi

if [ -n "$PKG_MANAGER" ]; then
    echo "    Detected package manager: $PKG_MANAGER"
else
    echo "    Warning: Could not detect package manager (dnf/apt/pacman)."
fi

# ---------------------------------------------------------------------------
# 2. Check required binaries
# ---------------------------------------------------------------------------
REQUIRED_CMDS=("python3" "cpio" "7z" "debugfs" "tune2fs" "resize2fs" "dtc")
MISSING=()

echo ""
echo "==> Checking required binaries..."
for cmd in "${REQUIRED_CMDS[@]}"; do
    if command -v "$cmd" > /dev/null 2>&1; then
        echo "    [OK]  $cmd"
    else
        echo "    [!!]  $cmd  <-- NOT FOUND"
        MISSING+=("$cmd")
    fi
done

# ---------------------------------------------------------------------------
# 3. Install missing packages
# ---------------------------------------------------------------------------
if [ ${#MISSING[@]} -gt 0 ]; then
    echo ""
    echo "==> Missing tools: ${MISSING[*]}"
    echo "    Attempting to install missing dependencies..."

    case "$PKG_MANAGER" in
        dnf)
            sudo dnf install -y python3 cpio p7zip p7zip-plugins e2fsprogs android-tools lz4-libs dtc
            ;;
        apt)
            sudo apt-get update
            sudo apt-get install -y python3 cpio p7zip-full e2fsprogs liblz4-1 device-tree-compiler avbtool 2>/dev/null \
                || sudo apt-get install -y python3 cpio p7zip-full e2fsprogs liblz4-1 device-tree-compiler
            ;;
        pacman)
            sudo pacman -Syu --needed python cpio p7zip e2fsprogs android-tools lz4 dtc
            ;;
        *)
            echo ""
            echo "    Cannot auto-install. Please manually install:"
            echo "      - python3"
            echo "      - cpio"
            echo "      - p7zip / p7zip-plugins  (provides 7z)"
            echo "      - e2fsprogs              (debugfs, tune2fs, resize2fs)"
            echo "      - android-tools          (avbtool, adb, fastboot)"
            echo "      - liblz4 / lz4-libs      (liblz4.so.1 for Python ctypes)"
            echo "      - dtc / device-tree-compiler"
            ;;
    esac
else
    echo ""
    echo "    All core system binaries are installed."
fi

# ---------------------------------------------------------------------------
# 4. Check liblz4 is accessible to Python
# ---------------------------------------------------------------------------
echo ""
echo "==> Checking liblz4 Python (ctypes) access..."
if python3 -c "import ctypes; ctypes.CDLL('liblz4.so.1')" 2>/dev/null; then
    echo "    [OK]  liblz4.so.1 is accessible via Python ctypes."
else
    echo "    [!!]  liblz4.so.1 NOT accessible via Python ctypes."
    echo "          lz4_legacy.py will fail on LZ4-compressed vendor_boot ramdisks."
    echo ""
    case "$PKG_MANAGER" in
        dnf)   echo "    Fix: sudo dnf install lz4-libs" ;;
        apt)   echo "    Fix: sudo apt-get install liblz4-1" ;;
        pacman) echo "    Fix: sudo pacman -S lz4" ;;
        *)     echo "    Fix: Install the liblz4 development/runtime package for your distro." ;;
    esac
fi

# ---------------------------------------------------------------------------
# 5. Check git submodules
# ---------------------------------------------------------------------------
echo ""
echo "==> Checking git submodules..."
MISSING_SUBMODULES=()
for submod in mkbootimg avb libufdt; do
    if [ -f "$SCRIPT_DIR/$submod/unpack_bootimg.py" ] || \
       [ -f "$SCRIPT_DIR/$submod/avbtool.py" ] || \
       [ -f "$SCRIPT_DIR/$submod/utils/src/mkdtboimg.py" ] || \
       [ -d "$SCRIPT_DIR/$submod" ] && [ -n "$(ls -A "$SCRIPT_DIR/$submod" 2>/dev/null)" ]; then
        echo "    [OK]  $submod/ submodule present"
    else
        echo "    [!!]  $submod/ is empty or missing"
        MISSING_SUBMODULES+=("$submod")
    fi
done

if [ ${#MISSING_SUBMODULES[@]} -gt 0 ]; then
    echo ""
    echo "    Initializing missing submodules..."
    git -C "$SCRIPT_DIR" submodule update --init --recursive --depth 1
fi

# ---------------------------------------------------------------------------
# 6. Make scripts executable
# ---------------------------------------------------------------------------
echo ""
echo "==> Making scripts executable..."
chmod +x "$SCRIPT_DIR/unpack_vendor_ramdisk.sh" \
         "$SCRIPT_DIR/repack_vendor_ramdisk.sh" \
         "$SCRIPT_DIR/unpack_dlkm.sh" \
         "$SCRIPT_DIR/repack_dlkm.sh" \
         "$SCRIPT_DIR/unpack_dtbo.sh" \
         "$SCRIPT_DIR/repack_dtbo.sh" \
         "$SCRIPT_DIR/lz4_legacy.py" 2>/dev/null || true
echo "    Done."

# ---------------------------------------------------------------------------
# 7. Final sanity check
# ---------------------------------------------------------------------------
echo ""
echo "==> Final sanity check..."

SANITY_OK=true

# lz4_legacy.py: since liblz4 is already verified above, just check the file exists and is valid Python
if python3 -c "
import ast, pathlib
src = pathlib.Path('$SCRIPT_DIR/lz4_legacy.py').read_text()
ast.parse(src)
print('ok')
" 2>/dev/null | grep -q ok; then
    echo "    [OK]  lz4_legacy.py syntax OK"
else
    echo "    [!!]  lz4_legacy.py has a syntax error"
    SANITY_OK=false
fi

# avbtool version
if [ -f "$SCRIPT_DIR/avb/avbtool.py" ]; then
    AVBTOOL_CMD=(python3 "$SCRIPT_DIR/avb/avbtool.py")
elif command -v avbtool >/dev/null 2>&1; then
    AVBTOOL_CMD=(avbtool)
else
    AVBTOOL_CMD=()
fi

if [ ${#AVBTOOL_CMD[@]} -gt 0 ] && "${AVBTOOL_CMD[@]}" version > /dev/null 2>&1; then
    AVBTOOL_VER=$("${AVBTOOL_CMD[@]}" version 2>&1 | head -1)
    echo "    [OK]  avbtool: $AVBTOOL_VER"
else
    echo "    [!!]  avbtool not working"
    SANITY_OK=false
fi

# debugfs version
if debugfs -V 2>&1 | grep -q "debugfs"; then
    DEBUGFS_VER=$(debugfs -V 2>&1 | head -1)
    echo "    [OK]  $DEBUGFS_VER"
else
    echo "    [!!]  debugfs not found or not working"
    SANITY_OK=false
fi

echo ""
if $SANITY_OK; then
    echo "==> Setup completed successfully! All checks passed."
else
    echo "==> Setup completed with warnings. Address the [!!] items above before using the scripts."
fi
echo "    Refer to README.md for usage details."
