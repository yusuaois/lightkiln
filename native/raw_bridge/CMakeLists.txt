cmake_minimum_required(VERSION 3.16)
project(lightkiln_raw VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

message(STATUS "==== lightkiln_raw build ====")
message(STATUS "  CMAKE_SOURCE_DIR         = ${CMAKE_SOURCE_DIR}")
message(STATUS "  CMAKE_CURRENT_SOURCE_DIR = ${CMAKE_CURRENT_SOURCE_DIR}")

set(LIBRAW_TARGET_FOUND FALSE)
# ============================================================================
# LibRaw from vcpkg, on Windows only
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
# LibRaw from its sources in third_party/libraw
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

    # Never define LIBRAW_NOTHREADS: the state of a decoder would then be shared by the whole process, and two photos
    # could not be decoded at the same time.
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
            /utf-8                                    # LibRaw's sources are UTF-8
            /wd4267 /wd4244 /wd4018 /wd4146           # size_t and int conversions
            /wd4819 /wd4251 /wd4273 /wd4996           # UTF-8, DLL interface, linkage, deprecated POSIX names
            /bigobj                                   # LibRaw's many template instantiations
            /wd4005                                   # ZERO redefined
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
# libdeflate (zlib compression and decompression), from third_party/libdeflate on every platform, never the system's
# ============================================================================
set(DEFLATE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/libdeflate")
add_library(lightkiln_deflate STATIC
    ${DEFLATE_PATH}/lib/adler32.c
    ${DEFLATE_PATH}/lib/deflate_compress.c
    ${DEFLATE_PATH}/lib/deflate_decompress.c
    ${DEFLATE_PATH}/lib/utils.c
    ${DEFLATE_PATH}/lib/zlib_compress.c
    ${DEFLATE_PATH}/lib/zlib_decompress.c
    ${DEFLATE_PATH}/lib/arm/cpu_features.c
    ${DEFLATE_PATH}/lib/x86/cpu_features.c
)
target_include_directories(lightkiln_deflate PUBLIC ${DEFLATE_PATH})
set_target_properties(lightkiln_deflate PROPERTIES
    C_STANDARD 11
    C_STANDARD_REQUIRED ON
    C_VISIBILITY_PRESET hidden
    POSITION_INDEPENDENT_CODE ON
)
if(MSVC)
    # MSVC defines __STDC_NO_ATOMICS__ only in C11 mode. Without it lib_common.h includes <stdatomic.h>.
    target_compile_options(lightkiln_deflate PRIVATE /std:c11 /wd4244 /wd4267 /wd4127)
    target_compile_definitions(lightkiln_deflate PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()

# ============================================================================
# libjxl (JPEG XL, decoding only), from third_party/libjxl on every platform, as the static library jxl_dec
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
# A function, so that these variables stay unchanged for the other projects.
function(lightkiln_add_jxl)
    set(CMAKE_POLICY_DEFAULT_CMP0077 NEW)
    set(BUILD_SHARED_LIBS OFF)
    set(BUILD_TESTING OFF)
    foreach(_part TOOLS DEVTOOLS DOXYGEN MANPAGES BENCHMARK EXAMPLES JNI SJPEG OPENEXR PLUGINS VIEWERS TCMALLOC FUZZERS
                  TRANSCODE_JPEG BOXES COVERAGE)
        set(JPEGXL_ENABLE_${_part} OFF CACHE BOOL "" FORCE)
    endforeach()
    set(JPEGXL_BUNDLE_LIBPNG OFF CACHE BOOL "" FORCE)
    set(JPEGXL_ENABLE_SKCMS ON CACHE BOOL "" FORCE)
    # Only the baseline NEON code on arm64.
    foreach(_target NEON_BF16 NEON_WITHOUT_AES SVE SVE2 SVE_256 SVE2_128)
        set(JPEGXL_ENABLE_HWY_${_target} OFF CACHE BOOL "" FORCE)
    endforeach()
    add_subdirectory("${JXL_PATH}" libjxl EXCLUDE_FROM_ALL)
endfunction()
lightkiln_add_jxl()

# ============================================================================
# The bridge library
# ============================================================================
add_library(lightkiln_raw SHARED
    src/lightkiln_raw.cpp
    src/file_io.cpp
    src/hdr_merge.cpp
    src/jxl_decode.cpp
    src/merge_job.cpp
    src/wide_dng.cpp
    src/wide_image.cpp
)

target_include_directories(lightkiln_raw PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

if(MSVC)
    # Newer MSVC initializes std::mutex at compile time, which crashes on the first lock with an older msvcp140.dll
    # (before 14.40). This keeps the initialization at run time.
    target_compile_definitions(lightkiln_raw PRIVATE _CRT_SECURE_NO_WARNINGS _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR)
    target_compile_options(lightkiln_raw PRIVATE /utf-8 /wd4005)
endif()

# Merges must be bit-identical everywhere, so the compiler must not fuse multiply and add.
if(NOT MSVC)
    set_source_files_properties(src/hdr_merge.cpp PROPERTIES COMPILE_OPTIONS "-ffp-contract=off")
endif()

find_package(Threads REQUIRED)
target_link_libraries(lightkiln_raw PRIVATE ${LIBRAW_LIB} lightkiln_deflate jxl_dec Threads::Threads)
# libdeflate marks its functions as visible. Keep them out of the exports of this library, because another library may
# bring its own copy.
if(UNIX AND NOT APPLE)
    target_link_options(lightkiln_raw PRIVATE "LINKER:--exclude-libs,liblightkiln_deflate.a")
endif()

# logcat
if(ANDROID)
    target_link_libraries(lightkiln_raw PRIVATE log)
endif()

set_target_properties(lightkiln_raw PROPERTIES OUTPUT_NAME "lightkiln_raw")

# iOS loads libraries only from frameworks. ios/build_native_library.sh runs this build and copies the result.
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    set_target_properties(lightkiln_raw PROPERTIES
        FRAMEWORK TRUE
        MACOSX_FRAMEWORK_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/ios/Info.plist.in
        INSTALL_NAME_DIR "@rpath"
        BUILD_WITH_INSTALL_NAME_DIR TRUE
    )
endif()

if(WIN32 AND NOT ANDROID)
    set(lightkiln_raw_bundled_libraries
        $<TARGET_FILE:lightkiln_raw>
        ${LIBRAW_RUNTIME_DLLS}
        PARENT_SCOPE
    )
endif()

# ============================================================================
# Native tests: configure with -DLIGHTKILN_RAW_TESTS=ON, run with ctest --output-on-failure
# ============================================================================
option(LIGHTKILN_RAW_TESTS "Build the native tests of lightkiln_raw" OFF)
if(LIGHTKILN_RAW_TESTS)
    enable_testing()
    function(lightkiln_raw_test name)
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

    lightkiln_raw_test(deflate_test)
    target_link_libraries(deflate_test PRIVATE lightkiln_deflate)

    lightkiln_raw_test(hdr_merge_test src/hdr_merge.cpp)
    target_link_libraries(hdr_merge_test PRIVATE Threads::Threads)

    lightkiln_raw_test(wide_dng_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(wide_dng_test PRIVATE lightkiln_deflate jxl_dec Threads::Threads)

    lightkiln_raw_test(wide_image_test src/wide_image.cpp src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(wide_image_test PRIVATE lightkiln_deflate jxl_dec Threads::Threads)

    # Uses the exported C interface, as Dart does, and compiles its own copy of the reader to check the results.
    lightkiln_raw_test(merge_job_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(merge_job_test PRIVATE lightkiln_raw ${LIBRAW_LIB} lightkiln_deflate jxl_dec Threads::Threads)

    # Makes its tiles with libjxl's encoder, so it links all of jxl. The released library has no encoder.
    lightkiln_raw_test(jxl_test src/wide_dng.cpp src/jxl_decode.cpp src/file_io.cpp)
    target_link_libraries(jxl_test PRIVATE lightkiln_raw lightkiln_deflate jxl Threads::Threads)
endif()
