#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <string>
#else
#define _FILE_OFFSET_BITS 64
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <unistd.h>
#endif

#include "file_io.h"

#include <algorithm>
#include <cstdint>
#include <new>

namespace lightkiln
{
#ifdef _WIN32
    namespace
    {
        // Most bytes read or written at once.
        constexpr size_t kChunk = size_t(1) << 30;

        bool widen(const char *utf8, std::wstring &out)
        {
            if (!utf8 || !*utf8)
                return false;
            const int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, nullptr, 0);
            if (n <= 0)
                return false;
            try
            {
                out.resize(static_cast<size_t>(n));
            }
            catch (const std::bad_alloc &)
            {
                return false;
            }
            MultiByteToWideChar(CP_UTF8, 0, utf8, -1, &out[0], n);
            return true;
        }
    } // namespace

    bool File::open(const char *utf8_path, Mode mode)
    {
        close();
        std::wstring path;
        if (!widen(utf8_path, path))
            return false;
        const HANDLE h = mode == Mode::read
                             ? CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                           FILE_ATTRIBUTE_NORMAL, nullptr)
                             : CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                                           FILE_ATTRIBUTE_NORMAL, nullptr);
        if (h == INVALID_HANDLE_VALUE)
            return false;
        handle_ = h;
        return true;
    }

    bool File::is_open() const { return handle_ != nullptr; }

    uint64_t File::size() const
    {
        LARGE_INTEGER n;
        if (!handle_ || !GetFileSizeEx(static_cast<HANDLE>(handle_), &n))
            return 0;
        return static_cast<uint64_t>(n.QuadPart);
    }

    bool File::read_at(uint64_t offset, void *dst, size_t count) const
    {
        if (!handle_)
            return false;
        char *p = static_cast<char *>(dst);
        while (count > 0)
        {
            OVERLAPPED at = {};
            at.Offset = static_cast<DWORD>(offset & 0xFFFFFFFFu);
            at.OffsetHigh = static_cast<DWORD>(offset >> 32);
            DWORD got = 0;
            if (!ReadFile(static_cast<HANDLE>(handle_), p, static_cast<DWORD>(std::min(count, kChunk)), &got, &at) || got == 0)
                return false;
            p += got;
            offset += got;
            count -= got;
        }
        return true;
    }

    bool File::write_at(uint64_t offset, const void *src, size_t count)
    {
        if (!handle_)
            return false;
        const char *p = static_cast<const char *>(src);
        while (count > 0)
        {
            OVERLAPPED at = {};
            at.Offset = static_cast<DWORD>(offset & 0xFFFFFFFFu);
            at.OffsetHigh = static_cast<DWORD>(offset >> 32);
            DWORD put = 0;
            if (!WriteFile(static_cast<HANDLE>(handle_), p, static_cast<DWORD>(std::min(count, kChunk)), &put, &at) || put == 0)
                return false;
            p += put;
            offset += put;
            count -= put;
        }
        return true;
    }

    bool File::sync() { return handle_ && FlushFileBuffers(static_cast<HANDLE>(handle_)) != 0; }

    void File::close()
    {
        if (handle_)
            CloseHandle(static_cast<HANDLE>(handle_));
        handle_ = nullptr;
    }

    bool File::remove(const char *utf8_path)
    {
        std::wstring path;
        return widen(utf8_path, path) && DeleteFileW(path.c_str()) != 0;
    }

    int64_t File::free_space(const char *utf8_dir)
    {
        std::wstring path;
        ULARGE_INTEGER available;
        if (!widen(utf8_dir, path) || !GetDiskFreeSpaceExW(path.c_str(), &available, nullptr, nullptr))
            return -1;
        return static_cast<int64_t>(std::min<ULONGLONG>(available.QuadPart, INT64_MAX));
    }
#else
    static_assert(sizeof(off_t) >= 8, "file offsets must be 64 bits");

    bool File::open(const char *utf8_path, Mode mode)
    {
        close();
        if (!utf8_path || !*utf8_path)
            return false;
        int flags = mode == Mode::read ? O_RDONLY : O_RDWR | O_CREAT | O_TRUNC;
#ifdef O_CLOEXEC
        flags |= O_CLOEXEC;
#endif
        do
            fd_ = ::open(utf8_path, flags, 0644);
        while (fd_ < 0 && errno == EINTR);
        return fd_ >= 0;
    }

    bool File::is_open() const { return fd_ >= 0; }

    uint64_t File::size() const
    {
        struct stat st;
        if (fd_ < 0 || fstat(fd_, &st) != 0 || st.st_size < 0)
            return 0;
        return static_cast<uint64_t>(st.st_size);
    }

    bool File::read_at(uint64_t offset, void *dst, size_t count) const
    {
        if (fd_ < 0)
            return false;
        char *p = static_cast<char *>(dst);
        while (count > 0)
        {
            const ssize_t got = pread(fd_, p, count, static_cast<off_t>(offset));
            if (got < 0 && errno == EINTR)
                continue;
            if (got <= 0)
                return false;
            p += got;
            offset += static_cast<uint64_t>(got);
            count -= static_cast<size_t>(got);
        }
        return true;
    }

    bool File::write_at(uint64_t offset, const void *src, size_t count)
    {
        if (fd_ < 0)
            return false;
        const char *p = static_cast<const char *>(src);
        while (count > 0)
        {
            const ssize_t put = pwrite(fd_, p, count, static_cast<off_t>(offset));
            if (put < 0 && errno == EINTR)
                continue;
            if (put <= 0)
                return false;
            p += put;
            offset += static_cast<uint64_t>(put);
            count -= static_cast<size_t>(put);
        }
        return true;
    }

    bool File::sync()
    {
        if (fd_ < 0)
            return false;
        int r;
        do
            r = fsync(fd_);
        while (r != 0 && errno == EINTR);
        return r == 0;
    }

    void File::close()
    {
        if (fd_ >= 0)
            ::close(fd_);
        fd_ = -1;
    }

    bool File::remove(const char *utf8_path) { return utf8_path && *utf8_path && ::unlink(utf8_path) == 0; }

    int64_t File::free_space(const char *utf8_dir)
    {
        struct statvfs s;
        if (!utf8_dir || !*utf8_dir || ::statvfs(utf8_dir, &s) != 0)
            return -1;
        const uint64_t bytes = static_cast<uint64_t>(s.f_bavail) * static_cast<uint64_t>(s.f_frsize);
        return static_cast<int64_t>(std::min<uint64_t>(bytes, INT64_MAX));
    }
#endif
} // namespace lightkiln
