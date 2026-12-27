cmake_minimum_required(VERSION 3.16)
project(e4pix_raw VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

message(STATUS "==== e4pix_raw build ====")
message(STATUS "  CMAKE_SOURCE_DIR         = ${CMAKE_SOURCE_DIR}")
message(STATUS "  CMAKE_CURRENT_SOURCE_DIR = ${CMAKE_CURRENT_SOURCE_DIR}")

set(LIBRAW_TARGET_FOUND FALSE)
# ============================================================================
# Windows 上探测 vcpkg（Android/Linux/macOS 跳过）
# ============================================================================
if(WIN32 AND NOT ANDROID AND NOT LIBRAW_TARGET_FOUND)
    set(_VCPKG_CANDIDATES "")
    if(DEFINED ENV{VCPKG_ROOT})
        list(APPEND _VCPKG_CANDIDATES "$ENV{VCPKG_ROOT}/installed/x64-windows")
    endif()
    list(APPEND _VCPKG_CANDIDATES
        "C:/vcpkg/installed/x64-windows"
        "C:/dev/vcpkg/installed/x64-windows"
    )
    foreach(_vcp ${_VCPKG_CANDIDATES})
        if(EXISTS "${_vcp}/include/libraw/libraw.h" AND EXISTS "${_vcp}/lib/raw.lib")
            message(STATUS "  ✅ Found LibRaw via vcpkg: ${_vcp}")
            set(LIBRAW_VCPKG_ROOT "${_vcp}")
            set(LIBRAW_TARGET_FOUND TRUE)
            break()
        endif()
    endforeach()

    if(LIBRAW_TARGET_FOUND)
        add_library(libraw_imported STATIC IMPORTED GLOBAL)
        set_target_properties(libraw_imported PROPERTIES
            IMPORTED_LOCATION "${LIBRAW_VCPKG_ROOT}/lib/raw.lib"
            INTERFACE_INCLUDE_DIRECTORIES "${LIBRAW_VCPKG_ROOT}/include"
        )
        set(LIBRAW_LIB libraw_imported)
        set(LIBRAW_RUNTIME_DLLS
            "${LIBRAW_VCPKG_ROOT}/bin/raw.dll"
        )
    endif()
endif()
# ============================================================================
# 从 third_party/libraw 源码构建（不依赖 vcpkg）
# ============================================================================
if(NOT LIBRAW_TARGET_FOUND)
    set(LIBRAW_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/libraw")

    if(NOT EXISTS "${LIBRAW_PATH}/libraw/libraw.h")
        message(FATAL_ERROR
            "\nLibRaw not found anywhere.\n"
            "  Tried vcpkg paths: ${_VCPKG_CANDIDATES}\n"
            "  Tried source path: ${LIBRAW_PATH}\n"
            "\nFix one of:\n"
            "  - Install via vcpkg: vcpkg install libraw:x64-windows\n"
            "  - Clone source: git clone https://github.com/LibRaw/LibRaw.git ${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/libraw\n"
        )
    endif()

    message(STATUS "  ✅ Building LibRaw from source: ${LIBRAW_PATH}")

    file(GLOB_RECURSE LIBRAW_SOURCES CONFIGURE_DEPENDS "${LIBRAW_PATH}/src/*.cpp")
    file(GLOB LIBRAW_INTERNAL_SOURCES CONFIGURE_DEPENDS "${LIBRAW_PATH}/internal/*.cpp")
    list(APPEND LIBRAW_SOURCES ${LIBRAW_INTERNAL_SOURCES})
    list(FILTER LIBRAW_SOURCES EXCLUDE REGEX ".*_ph\\.cpp$")

    list(LENGTH LIBRAW_SOURCES _libraw_src_count)
    message(STATUS "  LibRaw source files to compile: ${_libraw_src_count}")

    add_library(libraw_static STATIC ${LIBRAW_SOURCES})
    target_include_directories(libraw_static PUBLIC ${LIBRAW_PATH})

    # 不能定义 LIBRAW_NOTHREADS：有它，解码中间的状态是全进程共用的，两张不能同时解
    target_compile_definitions(libraw_static PUBLIC
        LIBRAW_NODLL
        LIBRAW_NODNG
        NO_JPEG
        NO_LCMS
        NO_JASPER
    )

    if(MSVC)
        target_compile_definitions(libraw_static PRIVATE
            _CRT_SECURE_NO_WARNINGS
            WIN32
            _WINDOWS
        )
        target_compile_options(libraw_static PRIVATE
            /utf-8                                    # 处理 LibRaw 的 UTF-8 源码
            /wd4267 /wd4244 /wd4018 /wd4146           # size_t/int 转换警告
            /wd4819 /wd4251 /wd4273 /wd4996           # UTF-8/dll接口/链接不一致/POSIX 弃用
            /bigobj                                   # LibRaw 模板膨胀
            /wd4005                                   # ZERO 宏重定义警告
        )
    else()
        target_compile_options(libraw_static PRIVATE
            -Wno-narrowing
            -Wno-implicit-function-declaration
            -Wno-unused-result
            -Wno-format-security
            -Wno-attributes
            -Wno-deprecated-declarations
        )
        set_target_properties(libraw_static PROPERTIES POSITION_INDEPENDENT_CODE ON)
    endif()

    set(LIBRAW_LIB libraw_static)
    set(LIBRAW_TARGET_FOUND TRUE)
    set(LIBRAW_RUNTIME_DLLS "")
endif()

# ============================================================================
# libdeflate（zlib 格式的压缩、解压）：四个平台都从 third_party/libdeflate 的源码编，不用系统里的
# ============================================================================
set(DEFLATE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/libdeflate")
add_library(e4pix_deflate STATIC
    ${DEFLATE_PATH}/lib/adler32.c
    ${DEFLATE_PATH}/lib/deflate_compress.c
    ${DEFLATE_PATH}/lib/deflate_decompress.c
    ${DEFLATE_PATH}/lib/utils.c
    ${DEFLATE_PATH}/lib/zlib_compress.c
    ${DEFLATE_PATH}/lib/zlib_decompress.c
    ${DEFLATE_PATH}/lib/arm/cpu_features.c
    ${DEFLATE_PATH}/lib/x86/cpu_features.c
)
target_include_directories(e4pix_deflate PUBLIC ${DEFLATE_PATH})
set_target_properties(e4pix_deflate PROPERTIES
    C_STANDARD 11
    C_STANDARD_REQUIRED ON
    C_VISIBILITY_PRESET hidden
    POSITION_INDEPENDENT_CODE ON
)
if(MSVC)
    # 不按 C11 编的话 lib_common.h 会去包含 <stdatomic.h>
    target_compile_options(e4pix_deflate PRIVATE /std:c11 /wd4244 /wd4267 /wd4127)
    target_compile_definitions(e4pix_deflate PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()

# ============================================================================
# libjxl（JPEG XL，只要解码）：四个平台都从 third_party/libjxl 的源码编成静态库 jxl_dec
# ============================================================================
set(JXL_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/libjxl")
foreach(_dep highway/CMakeLists.txt brotli/CMakeLists.txt skcms/skcms.h)
    if(NOT EXISTS "${JXL_PATH}/third_party/${_dep}")
        message(FATAL_ERROR
            "\nlibjxl or one of its dependencies is missing: ${JXL_PATH}/third_party/${_dep}\n"
            "Fix:\n"
            "  git submodule update --init third_party/libjxl\n"
            "  git -C third_party/libjxl submodule update --init --depth 1"
            " third_party/highway third_party/brotli third_party/skcms\n"
        )
    endif()
endforeach()
# 在函数里设：别的工程也用的这几个变量不受影响
function(e4pix_add_jxl)
    set(CMAKE_POLICY_DEFAULT_CMP0077 NEW)
    set(BUILD_SHARED_LIBS OFF)
    set(BUILD_TESTING OFF)
    foreach(_part TOOLS DEVTOOLS DOXYGEN MANPAGES BENCHMARK EXAMPLES JNI SJPEG OPENEXR PLUGINS VIEWERS TCMALLOC FUZZERS
                  TRANSCODE_JPEG BOXES COVERAGE)
        set(JPEGXL_ENABLE_${_part} OFF CACHE BOOL "" FORCE)
    endforeach()
    set(JPEGXL_BUNDLE_LIBPNG OFF CACHE BOOL "" FORCE)
    set(JPEGXL_ENABLE_SKCMS ON CACHE BOOL "" FORCE)
    # arm64 上只留一套 NEON 的代码
    foreach(_target NEON_BF16 NEON_WITHOUT_AES SVE SVE2 SVE_256 SVE2_128)
        set(JPEGXL_ENABLE_HWY_${_target} OFF CACHE BOOL "" FORCE)
    endforeach()
    add_subdirectory("${JXL_PATH}" libjxl EXCLUDE_FROM_ALL)
endfunction()
e4pix_add_jxl()

# ============================================================================
# 桥接动态库
# ============================================================================
add_library(e4pix_raw SHARED
    src/e4pix_raw.cpp
    src/file_io.cpp
    src/hdr_merge.cpp
    src/jxl_decode.cpp
    src/merge_job.cpp
    src/wide_dng.cpp
    src/wide_image.cpp
)

target_include_directories(e4pix_raw PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

if(MSVC)
    # 新的 MSVC 把 std::mutex 改成编译时初始化，系统里旧的 msvcp140.dll（< 14.40）一加锁就空指针崩溃；
    # 这个定义让它照旧在运行时初始化
    target_compile_definitions(e4pix_raw PRIVATE _CRT_SECURE_NO_WARNINGS _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR)
    target_compile_options(e4pix_raw PRIVATE /utf-8 /wd4005)
endif()

# 合成的结果要逐位可重复：不让编译器把乘和加并成一步
if(NOT MSVC)
    set_source_files_properties(src/hdr_merge.cpp PROPERTIES COMPILE_OPTIONS "-ffp-contract=off")
endif()

find_package(Threads REQUIRED)
target_link_libraries(e4pix_raw PRIVATE ${LIBRAW_LIB} e4pix_deflate jxl_dec Threads::Threads)
# libdeflate 的接口自带「可见」的标记：不让它们从这个动态库里露出去（别的库可能带着自己的一份）
if(UNIX AND NOT APPLE)
    target_link_options(e4pix_raw PRIVATE "LINKER:--exclude-libs,libe4pix_deflate.a")
endif()

# logcat
if(ANDROID)
    target_link_libraries(e4pix_raw PRIVATE log)
endif()

set_target_properties(e4pix_raw PROPERTIES OUTPUT_NAME "e4pix_raw")

if(WIN32 AND NOT ANDROID)
    set(e4pix_raw_bundled_libraries
        $<TARGET_FILE:e4pix_raw>
        ${LIBRAW_RUNTIME_DLLS}
        PARENT_SCOPE
    )
endif()

# ============================================================================
# 原生测试（-DE4PIX_RAW_TESTS=ON 才编；跑：ctest --output-on-failure）
# ============================================================================
option(E4PIX_RAW_TESTS "Build the native tests of e4pix_raw" OFF)
if(E4PIX_RAW_TESTS)
    enable_testing()
    function(e4pix_raw_test name)
        add_executable(${name} test/${name}.cpp ${ARGN})
        target_include_directories(${name} PRIVATE
            ${CMAKE_CURRENT_SOURCE_DIR}/include
            ${CMAKE_CURRENT_SOURCE_DIR}/src
            ${CMAKE_CURRENT_SOURCE_DIR}/test
        )
        if(MSVC)
            target_compile_definitions(${name} PRIVATE _CRT_SECURE_NO_WARNINGS)
            target_compile_options(${name} PRIVATE /utf-8)
        endif()
        add_test(NAME ${name} COMMAND ${name})
    endfunction()

    e4pix_raw_test(deflate_test)
    target_link_libraries(deflate_test PRIVATE e4pix_deflate)

    e4pix_raw_test(hdr_merge_test src/hdr_merge.cpp)
    target_link_libraries(hdr_merge_test PRIVATE Threads::Threads)

    e4pix_raw_test(wide_dng_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(wide_dng_test PRIVATE e4pix_deflate jxl_dec Threads::Threads)

    e4pix_raw_test(wide_image_test src/wide_image.cpp src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(wide_image_test PRIVATE e4pix_deflate jxl_dec Threads::Threads)

    # 走导出的 C 接口（和 Dart 用的是同一份），自己再编一份读文件的代码来核对结果
    e4pix_raw_test(merge_job_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(merge_job_test PRIVATE e4pix_raw ${LIBRAW_LIB} e4pix_deflate jxl_dec Threads::Threads)

    # 块用 libjxl 的编码器造：链整个 jxl（解码也在里面），发布的库里没有编码
    e4pix_raw_test(jxl_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(jxl_test PRIVATE e4pix_raw e4pix_deflate jxl Threads::Threads)
endif()
