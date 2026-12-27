// Assertions for native tests, without a test framework. A failure is recorded and the test goes
// on. End main with `return check_summary();`.
#ifndef E4PIX_TEST_CHECK_H
#define E4PIX_TEST_CHECK_H

#include <cmath>
#include <cstdio>

namespace e4pix_test
{
    inline int &failures()
    {
        static int n = 0;
        return n;
    }
    inline int &checks()
    {
        static int n = 0;
        return n;
    }
    inline void fail(const char *file, int line, const char *what)
    {
        failures()++;
        std::fprintf(stderr, "FAIL %s:%d  %s\n", file, line, what);
    }
} // namespace e4pix_test

#define CHECK(cond)                                         \
    do                                                      \
    {                                                       \
        e4pix_test::checks()++;                             \
        if (!(cond))                                        \
            e4pix_test::fail(__FILE__, __LINE__, #cond);    \
    } while (0)

// Also prints both numbers on failure.
#define CHECK_OP(a, op, b)                                                                      \
    do                                                                                          \
    {                                                                                           \
        e4pix_test::checks()++;                                                                 \
        const double check_a = static_cast<double>(a), check_b = static_cast<double>(b);        \
        if (!(check_a op check_b))                                                              \
        {                                                                                       \
            e4pix_test::fail(__FILE__, __LINE__, #a " " #op " " #b);                            \
            std::fprintf(stderr, "     %.9g  vs  %.9g\n", check_a, check_b);                    \
        }                                                                                       \
    } while (0)

#define SECTION(name) std::printf("== %s\n", name)

inline int check_summary()
{
    std::printf("%d checks, %d failed\n", e4pix_test::checks(), e4pix_test::failures());
    return e4pix_test::failures() == 0 ? 0 : 1;
}

#endif // E4PIX_TEST_CHECK_H
