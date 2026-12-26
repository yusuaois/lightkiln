// 按位置读写的文件：路径是 UTF-8（Windows 上转成宽字符再开），偏移 64 位。
// read_at 可以几个线程同时调
#ifndef E4PIX_FILE_IO_H
#define E4PIX_FILE_IO_H

#include <cstddef>
#include <cstdint>

namespace e4pix
{
    class File
    {
      public:
        enum class Mode
        {
            read,
            // 新建（已经有就清空），可读可写
            create
        };

        File() = default;
        ~File() { close(); }
        File(const File &) = delete;
        File &operator=(const File &) = delete;

        bool open(const char *utf8_path, Mode mode);
        bool is_open() const;
        // 文件现在多大；量不出来回 0
        uint64_t size() const;
        // 读不满、写不满都算失败
        bool read_at(uint64_t offset, void *dst, size_t count) const;
        bool write_at(uint64_t offset, const void *src, size_t count);
        // 刷到盘上
        bool sync();
        void close();

        static bool remove(const char *utf8_path);
        // 这个文件夹所在的盘还能写多少字节；量不出来回 −1
        static int64_t free_space(const char *utf8_dir);

      private:
#ifdef _WIN32
        void *handle_ = nullptr;
#else
        int fd_ = -1;
#endif
    };
} // namespace e4pix

#endif // E4PIX_FILE_IO_H
