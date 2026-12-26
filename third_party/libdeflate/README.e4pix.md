# libdeflate 1.27

MIT 许可，原文在 `COPYING`。

这里只有 zlib 格式的压缩和解压用得到的文件（上游 `CMakeLists.txt` 里 `LIBDEFLATE_COMPRESSION_SUPPORT`、
`LIBDEFLATE_DECOMPRESSION_SUPPORT`、`LIBDEFLATE_ZLIB_SUPPORT` 三项列出的那些），内容没有改动；gzip、crc32 和
命令行程序没有放进来。由 `native/raw_bridge/CMakeLists.txt` 编成静态库 `e4pix_deflate`。

升级：用新版本里同名的文件整个换掉，`lib/` 下多出来的头文件照上游的清单补上。
