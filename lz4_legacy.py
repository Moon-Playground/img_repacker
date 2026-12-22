#!/usr/bin/env python3
"""
lz4_legacy.py - Helper script to compress/decompress Android LZ4 legacy frames.
Works with standard Android boot/vendor_boot ramdisks using system liblz4.
"""

import sys
import os
import struct
import ctypes
import ctypes.util

def get_liblz4():
    # Try finding system liblz4
    libname = ctypes.util.find_library('lz4') or 'liblz4.so.1' or 'liblz4.so'
    try:
        lib = ctypes.CDLL(libname)
    except OSError:
        lib = ctypes.CDLL('liblz4.so.1')

    lib.LZ4_decompress_safe.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int]
    lib.LZ4_decompress_safe.restype = ctypes.c_int

    if hasattr(lib, 'LZ4_compress_HC'):
        lib.LZ4_compress_HC.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
        lib.LZ4_compress_HC.restype = ctypes.c_int
    else:
        lib.LZ4_compress_default.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int]
        lib.LZ4_compress_default.restype = ctypes.c_int

    return lib

LZ4_MAGIC = b'\x02\x21\x4c\x18'
BLOCK_SIZE_8MB = 8 * 1024 * 1024

def decompress(input_path, output_path):
    lib = get_liblz4()
    with open(input_path, 'rb') as f_in, open(output_path, 'wb') as f_out:
        magic = f_in.read(4)
        if magic != LZ4_MAGIC:
            raise ValueError(f"Not an LZ4 legacy frame (magic: {magic.hex() if magic else 'empty'})")

        while True:
            chunk_size_bytes = f_in.read(4)
            if not chunk_size_bytes or len(chunk_size_bytes) < 4:
                break
            block_size = struct.unpack('<I', chunk_size_bytes)[0]
            if block_size == 0:
                break
            compressed_data = f_in.read(block_size)
            # Allocate destination buffer (up to 8MB max block size + margin)
            dst_capacity = BLOCK_SIZE_8MB + 65536
            dst = ctypes.create_string_buffer(dst_capacity)
            res = lib.LZ4_decompress_safe(compressed_data, dst, block_size, dst_capacity)
            if res < 0:
                raise RuntimeError(f"Decompression error code: {res}")
            f_out.write(dst.raw[:res])

def compress(input_path, output_path, block_size=BLOCK_SIZE_8MB, level=9):
    lib = get_liblz4()
    use_hc = hasattr(lib, 'LZ4_compress_HC')

    with open(input_path, 'rb') as f_in, open(output_path, 'wb') as f_out:
        f_out.write(LZ4_MAGIC)
        dst_capacity = block_size + 65536
        dst = ctypes.create_string_buffer(dst_capacity)

        while True:
            chunk = f_in.read(block_size)
            if not chunk:
                break
            src_len = len(chunk)
            if use_hc:
                compressed_len = lib.LZ4_compress_HC(chunk, dst, src_len, dst_capacity, level)
            else:
                compressed_len = lib.LZ4_compress_default(chunk, dst, src_len, dst_capacity)

            if compressed_len <= 0:
                raise RuntimeError("Compression failed")

            f_out.write(struct.pack('<I', compressed_len))
            f_out.write(dst.raw[:compressed_len])

def main():
    if len(sys.argv) < 4 or sys.argv[1] not in ('-d', '-c'):
        print(f"Usage: {sys.argv[0]} -d <input.lz4> <output.cpio>", file=sys.stderr)
        print(f"       {sys.argv[0]} -c <input.cpio> <output.lz4> [level 1-9]", file=sys.stderr)
        sys.exit(1)

    mode = sys.argv[1]
    src = sys.argv[2]
    dst = sys.argv[3]

    if mode == '-d':
        decompress(src, dst)
    elif mode == '-c':
        level = int(sys.argv[4]) if len(sys.argv) > 4 else 9
        compress(src, dst, level=level)

if __name__ == '__main__':
    main()

