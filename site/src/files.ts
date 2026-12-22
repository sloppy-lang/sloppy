// The WASI shim's files in memory, made to grow by doubling. As it comes, a file is copied whole each time something is written past its
// end, and clang writes an object a few bytes at a time: a megabyte of source took 13 seconds of copying. Importing this changes every file
// the shim opens in the same worker.
import { OpenFile, wasi } from "@bjorn3/browser_wasi_shim";

function put(open: OpenFile, data: Uint8Array, at: number) {
  const file = open.file;
  if (file.readonly) return { ret: wasi.ERRNO_BADF, nwritten: 0 };
  const end = at + data.byteLength;
  if (end > file.data.byteLength) {
    // What's past the end of `data` in its buffer is room that was left the last time.
    if (file.data.byteOffset !== 0 || end > file.data.buffer.byteLength) {
      const grown = new Uint8Array(Math.max(end, 2 * file.data.byteLength, 4096));
      grown.set(file.data);
      file.data = grown.subarray(0, end);
    } else {
      file.data = new Uint8Array(file.data.buffer, 0, end).fill(0, file.data.byteLength);
    }
  }
  file.data.set(data, at);
  return { ret: wasi.ERRNO_SUCCESS, nwritten: data.byteLength };
}

OpenFile.prototype.fd_write = function (data) {
  const wrote = put(this, data, Number(this.file_pos));
  this.file_pos += BigInt(wrote.nwritten);
  return wrote;
};

OpenFile.prototype.fd_pwrite = function (data, offset) {
  return put(this, data, Number(offset));
};
