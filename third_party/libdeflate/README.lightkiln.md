# libdeflate 1.27

MIT license; the text is in `COPYING`.

This folder holds only the files needed to compress and decompress data in the zlib format, unchanged: those that the
upstream `CMakeLists.txt` lists under `LIBDEFLATE_COMPRESSION_SUPPORT`, `LIBDEFLATE_DECOMPRESSION_SUPPORT` and
`LIBDEFLATE_ZLIB_SUPPORT`. Gzip, crc32 and the command line programs are left out. `native/raw_bridge/CMakeLists.txt`
builds the files into the static library `lightkiln_deflate`.

To update, replace each file with the one of the same name from the new version, and add the headers that upstream has
added under `lib/`.
