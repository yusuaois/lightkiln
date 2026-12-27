#ifndef LIGHTKILN_THREADS_H
#define LIGHTKILN_THREADS_H

#include <cstddef>
#include <exception>
#include <thread>
#include <vector>

namespace lightkiln
{
    // Runs work(thread index) on count threads including the calling one, and returns when all are
    // done. Uses fewer when threads cannot be started.
    template <class Work>
    void run_threads(size_t count, const Work &work)
    {
        std::vector<std::thread> pool;
        try
        {
            for (size_t i = 1; i < count; i++)
                pool.emplace_back([&work, i] { work(i); });
        }
        catch (const std::exception &)
        {
        }
        work(size_t(0));
        for (std::thread &t : pool)
            t.join();
    }
} // namespace lightkiln

#endif // LIGHTKILN_THREADS_H
