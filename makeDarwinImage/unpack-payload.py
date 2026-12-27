#!/usr/bin/env python3
"""Decompress an Apple pbzx archive (used for package Payload files)."""
import lzma
import sys


def main():
    if len(sys.argv) != 2:
        print("usage: unpack-payload.py PAYLOAD", file=sys.stderr)
        return 2

    with open(sys.argv[1], "rb") as fh:
        data = fh.read()

    if data[:4] != b"pbzx":
        print("not a pbzx archive", file=sys.stderr)
        return 1

    # Header: 4-byte magic, 8-byte flags/alignment field, then chunks of
    # [u64 big-endian uncompressed size][u64 big-endian compressed size][xz].
    offset = 12
    out = sys.stdout.buffer
    while offset < len(data):
        usize = int.from_bytes(data[offset:offset + 8], "big")
        csize = int.from_bytes(data[offset + 8:offset + 16], "big")
        offset += 16
        if csize == 0:
            break
        if offset + csize > len(data):
            print("truncated pbzx chunk", file=sys.stderr)
            return 1
        chunk = data[offset:offset + csize]
        offset += csize
        decoded = lzma.decompress(chunk)
        if len(decoded) != usize:
            print("pbzx chunk size mismatch", file=sys.stderr)
            return 1
        out.write(decoded)
    return 0


if __name__ == "__main__":
    sys.exit(main())
