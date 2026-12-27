# lightkiln_camera: libgphoto2's ptp2 driver, sending and receiving through src/channel.h.
# build.sh is the usual way to build it. To build only against the fake camera and run the tests (Linux):
#   cmake -S . -B build && cmake --build build && ctest --test-dir build
# MSVC cannot compile libgphoto2. On Windows, use the gcc of MinGW.
#
# src/transport.c and src/compat/ replace libgphoto2's usb.c, its port locks and its driver loading.
cmake_minimum_required(VERSION 3.24)
project(lightkiln_camera C CXX)
if(MSVC)
  message(FATAL_ERROR "libgphoto2 needs GCC")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)

include(FetchContent)
FetchContent_Declare(libgphoto2
  URL https://downloads.sourceforge.net/project/gphoto/libgphoto/2.5.33/libgphoto2-2.5.33.tar.xz
  URL_HASH SHA256=28825f767a85544cb58f6e15028f8e53a5bb37a62148b3f1708b524781c3bef2
  PATCH_COMMAND patch -p1 -i ${CMAKE_CURRENT_SOURCE_DIR}/patches/0001-keep-new-file-events.patch
        COMMAND patch -p1 -i ${CMAKE_CURRENT_SOURCE_DIR}/patches/0002-caller-releases-memory.patch)
FetchContent_MakeAvailable(libgphoto2)
set(LIBGPHOTO2 ${libgphoto2_SOURCE_DIR})

add_library(gphoto2_ptp2 OBJECT
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port/gphoto2-port.c
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port/gphoto2-port-info-list.c
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port/gphoto2-port-log.c
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port/gphoto2-port-portability.c
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port/gphoto2-port-result.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-abilities-list.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-camera.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-context.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-file.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-filesys.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-list.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-result.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-setting.c
  ${LIBGPHOTO2}/libgphoto2/gphoto2-widget.c
  ${LIBGPHOTO2}/camlibs/ptp2/chdk.c
  ${LIBGPHOTO2}/camlibs/ptp2/config.c
  ${LIBGPHOTO2}/camlibs/ptp2/fujiptpip.c
  ${LIBGPHOTO2}/camlibs/ptp2/library.c
  ${LIBGPHOTO2}/camlibs/ptp2/olympus-wrap.c
  ${LIBGPHOTO2}/camlibs/ptp2/ptp.c
  ${LIBGPHOTO2}/camlibs/ptp2/ptpip.c)
target_include_directories(gphoto2_ptp2 PUBLIC
  src/compat
  ${LIBGPHOTO2}
  ${LIBGPHOTO2}/libgphoto2
  ${LIBGPHOTO2}/libgphoto2_port
  ${LIBGPHOTO2}/libgphoto2_port/libgphoto2_port
  ${LIBGPHOTO2}/camlibs/ptp2)
target_compile_definitions(gphoto2_ptp2 PUBLIC _GPHOTO2_INTERNAL_CODE _GNU_SOURCE __USE_MINGW_ANSI_STDIO=1 PRIVATE CAMLIBS="" IOLIBS="")
target_compile_options(gphoto2_ptp2 PRIVATE -w)

add_library(camera_helper OBJECT src/main.c src/transport.c)
target_include_directories(camera_helper PUBLIC src)
target_compile_options(camera_helper PRIVATE -Wall $<$<PLATFORM_ID:Windows>:-Wno-format>)
target_link_libraries(camera_helper PUBLIC gphoto2_ptp2)

if(WIN32)
  add_executable(lightkiln_camera src/channel_wpd.cpp)
  target_link_libraries(lightkiln_camera camera_helper gphoto2_ptp2 ole32 uuid ws2_32 -static -s)
  # Runs on the fake camera and is not released: cmake --build build --target lightkiln_camera_fake
  add_executable(lightkiln_camera_fake EXCLUDE_FROM_ALL src/channel_wpd.cpp test/fake_wpd.cpp test/fake_camera.c)
  target_link_libraries(lightkiln_camera_fake camera_helper gphoto2_ptp2 ole32 uuid ws2_32 pthread -static)
  set_source_files_properties(test/fake_wpd.cpp test/fake_camera.c PROPERTIES COMPILE_DEFINITIONS
    "channel_list=fake_list;channel_open=fake_open;channel_close=fake_close;channel_lost=fake_lost;channel_run=fake_run;channel_event=fake_event;channel_dropped=fake_dropped;channel_wait=fake_wait;channel_wake=fake_wake")
else()
  add_executable(lightkiln_camera test/fake_camera.c)
  target_link_libraries(lightkiln_camera camera_helper gphoto2_ptp2 m pthread)
  enable_testing()
  add_test(NAME fake_camera COMMAND python3 ${CMAKE_CURRENT_SOURCE_DIR}/test/run.py $<TARGET_FILE:lightkiln_camera>)
endif()
target_compile_options(lightkiln_camera PRIVATE -Wall)
