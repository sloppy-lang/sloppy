# Python's side of tests/deflate/test.sh, run with `python3 -I`:
#
#   theirs.py make OUT FILE...        each FILE as `zlib` compresses it, into OUT: raw deflate and zlib, at four levels and with each strategy, and zlib with a small
#                                     window. Prints the name of each, and of the file it came from
#   theirs.py check raw|zlib PACKED FILE   whether `zlib` reads PACKED back as FILE, with nothing left over: `same`, or what's wrong
#   theirs.py sums FILE               its CRC-32 and its Adler-32
import os
import sys
import zlib

STRATEGIES = {"default": zlib.Z_DEFAULT_STRATEGY, "fixed": zlib.Z_FIXED, "huffman": zlib.Z_HUFFMAN_ONLY, "rle": zlib.Z_RLE, "filtered": zlib.Z_FILTERED}

if sys.argv[1] == "make":
    out = sys.argv[2]
    for path in sys.argv[3:]:
        data = open(path, "rb").read()
        made = []
        for level in (0, 1, 6, 9):
            made.append((f"level{level}", level, zlib.Z_DEFAULT_STRATEGY, 15))
        for name, strategy in STRATEGIES.items():
            made.append((name, 6, strategy, 15))
        made.append(("window9", 9, zlib.Z_DEFAULT_STRATEGY, 9))
        for name, level, strategy, bits in made:
            for kind, wbits in (("raw", -bits), ("zlib", bits)):
                c = zlib.compressobj(level, zlib.DEFLATED, wbits, 8, strategy)
                packed = f"{out}/{os.path.basename(path)}.{name}.{kind}"
                with open(packed, "wb") as f:
                    f.write(c.compress(data) + c.flush())
                print(kind, packed, path)
elif sys.argv[1] == "check":
    d = zlib.decompressobj(-15 if sys.argv[2] == "raw" else 15)
    try:
        back = d.decompress(open(sys.argv[3], "rb").read()) + d.flush()
    except zlib.error as e:
        print(e)
        sys.exit(0)
    if not d.eof or d.unused_data:
        print(f"it isn't at its end, or {len(d.unused_data)} bytes are left over")
    else:
        print("same" if back == open(sys.argv[4], "rb").read() else "it reads as something else")
else:
    data = open(sys.argv[2], "rb").read()
    print(zlib.crc32(data), zlib.adler32(data))
