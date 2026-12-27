// File with access by position. Paths are UTF-8 (converted to wide characters on Windows), offsets
// have 64 bits. Several threads may call read_at at the same time.
#ifndef LIGHTKILN_FILE_IO_H
#define LIGHTKILN_FILE_IO_H

#include <cstddef>
#include <cstdint>

namespace lightkiln
{
    class File
    {
      public:
        enum class Mode
        {
            read,
            // new or truncated file, for reading and writing
            create
        };

        File() = default;
        ~File() { close(); }
        File(const File &) = delete;
        File &operator=(const File &) = delete;

        bool open(const char *utf8_path, Mode mode);
        bool is_open() const;
        // Current size of the file, 0 when unknown.
        uint64_t size() const;
        // An incomplete read or write counts as a failure.
        bool read_at(uint64_t offset, void *dst, size_t count) const;
        bool write_at(uint64_t offset, const void *src, size_t count);
        // Flushes to disk.
        bool sync();
        void close();

        static bool remove(const char *utf8_path);
        // Free space in bytes on the disk of this folder, −1 when unknown.
        static int64_t free_space(const char *utf8_dir);

      private:
#ifdef _WIN32
        void *handle_ = nullptr;
#else
        int fd_ = -1;
#endif
    };
} // namespace lightkiln

#endif // LIGHTKILN_FILE_IO_H
