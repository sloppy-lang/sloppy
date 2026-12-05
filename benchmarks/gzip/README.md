# Gzip benchmarks

Two things: `gzip.Compressor` against zlib, zlib-ng and libdeflate, and a server streaming gzipped JSON against Node, Bun and Go. Past results are in sloppy-dev's [`measurements/benchmarks/gzip`](../../../sloppy-dev/measurements/benchmarks/gzip/README.md).

## The compressors

`http.gzip()` compresses a long response in pieces of about 64 KiB, and sends each as soon as it's compressed. So this measures speed and size on flushed pieces, and what each open stream holds:

| | Between pieces | Each stream holds |
|---|---|---|
| Sloppy | nothing but a checksum and a count | a few dozen bytes |
| libdeflate, `pieces` | nothing: it only compresses a whole buffer | nothing |
| zlib and zlib-ng, `pieces` | nothing: `deflateReset` after each | nothing |
| zlib and zlib-ng, `window` | 32 KiB of what came before | about 256 KiB, as nginx, Node and Go do it |

`compare.c` runs all of these over the same file, cut the same way, on one pinned core. It counts CPU time and takes the best of several rounds. Output is counted as what would be sent, with a flush after each piece. libdeflate can't end on a flush, so five bytes per piece stand in for it.

`corpus.py` writes the files, always the same bytes: `rows.json` is a database of orders as JSON, `logs.txt` is structured log lines, `code.txt` is this repository's sources, and `noise.bin` doesn't compress.

## The servers

`e2e/` is the same server in Sloppy, Go, Node and Bun. It sends 300,000 rows, each encoded on its own, in 64 KiB pieces, each flushed through gzip. Each uses its standard library's JSON and gzip at their defaults. The server runs on one core, and curl reads on another without decompressing.

## Running them

```sh
./run.sh [PIECE_BYTES] [ROUNDS]     # needs zlib, zlib-ng and libdeflate's headers
e2e/run.sh [ROWS] [ROUNDS]          # needs go, node and bun, and compiler/build/sloppy-fast
```

`roundtrip.c`, built with `-fsanitize=address,undefined`, reads what `sl_gzip.c` writes with zlib and with itself. It also hands damaged input to both, to check they agree.
