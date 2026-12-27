# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(lightkiln LANGUAGES CXX)

add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS)
add_compile_options("$<$<CXX_COMPILER_ID:MSVC>:/utf-8>")
add_compile_options("$<$<C_COMPILER_ID:MSVC>:/utf-8>")

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "lightkiln")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# Run the Flutter tool portions of the build. This must not be removed.
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/raw_bridge" "${CMAKE_BINARY_DIR}/lightkiln_raw")
set_target_properties(lightkiln_raw PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY_DEBUG "${CMAKE_BINARY_DIR}/runner/Debug"
    RUNTIME_OUTPUT_DIRECTORY_RELEASE "${CMAKE_BINARY_DIR}/runner/Release"
    RUNTIME_OUTPUT_DIRECTORY_PROFILE "${CMAKE_BINARY_DIR}/runner/Profile"
)
list(APPEND PLUGIN_BUNDLED_LIBRARIES ${lightkiln_raw_bundled_libraries})

# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)

# onnxruntime_v2 1.23.0 exports onnxruntime_bundled_libraries, because its project is named onnxruntime, but
# generated_plugins.cmake reads onnxruntime_v2_bundled_libraries, so the plugin's onnxruntime.dll is not installed.
# Without it DynamicLibrary.open('onnxruntime.dll') loads a placeholder of the same name from System32, which exports
# nothing, and subject masks and super-resolution fail with "Failed to lookup symbol 'OrtGetApiBase'".
# Install it here.
if(NOT onnxruntime_v2_bundled_libraries)
  list(APPEND PLUGIN_BUNDLED_LIBRARIES ${onnxruntime_bundled_libraries})
endif()
# Checks the file to install, not the output folder, where an old DLL could hide the problem.
set(LIGHTKILN_ORT_DLL "")
foreach(lib IN LISTS PLUGIN_BUNDLED_LIBRARIES)
  if(lib MATCHES "[/\\\\]onnxruntime\\.dll$" AND EXISTS "${lib}")
    set(LIGHTKILN_ORT_DLL "${lib}")
  endif()
endforeach()
if(NOT LIGHTKILN_ORT_DLL)
  message(FATAL_ERROR
    "onnxruntime.dll is not among the plugin libraries to install; SAM and "
    "super-resolution would fail to load. Check onnxruntime_v2's "
    "windows/CMakeLists.txt (see the comment above).")
endif()


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# The camera helper, built by native/camera/build.sh. Without it only tethering does not work, but a release must have
# it.
set(LIGHTKILN_CAMERA_EXE "${CMAKE_SOURCE_DIR}/../build/camera/lightkiln_camera.exe")
if(NOT EXISTS "${LIGHTKILN_CAMERA_EXE}")
  if(DEFINED ENV{CI})
    set(LIGHTKILN_CAMERA_MISSING FATAL_ERROR)
  else()
    set(LIGHTKILN_CAMERA_MISSING WARNING)
  endif()
  message(${LIGHTKILN_CAMERA_MISSING}
    "build/camera/lightkiln_camera.exe is missing, so cameras cannot be connected. "
    "Run native/camera/build.sh on Ubuntu or in WSL, then build again.")
endif()
install(FILES "${LIGHTKILN_CAMERA_EXE}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime OPTIONAL)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Checks that onnxruntime.dll was installed.
install(CODE "
  if(NOT EXISTS \"${INSTALL_BUNDLE_LIB_DIR}/onnxruntime.dll\")
    message(FATAL_ERROR \"onnxruntime.dll missing from ${INSTALL_BUNDLE_LIB_DIR}\")
  endif()
  " COMPONENT Runtime)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)