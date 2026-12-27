#ifndef E4PIX_THREADS_H
#define E4PIX_THREADS_H

#include <cstddef>
#include <exception>
#include <thread>
#include <vector>

namespace e4pix
{
    // count 个线程（调用的这一个算在内）各跑一遍 work(第几个线程)，都跑完才回来。开不出来的就少几个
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
} // namespace e4pix

#endif // E4PIX_THREADS_H
