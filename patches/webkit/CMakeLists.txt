# -----------------------------------------------------------------------------
# Determine CMake version and build type.
# -----------------------------------------------------------------------------
# NOTE: cmake_minimum_required() and project() *MUST* be the two first commands
# used, see https://cmake.org/cmake/help/v3.3/command/project.html -- the
# latter in particular handles loading a bunch of shared CMake definitions
# and loading the cross-compilation settings from CMAKE_TOOLCHAIN_FILE.

cmake_minimum_required(VERSION 3.20)

# --- Zawra Project Overrides ---
# Silence noisy compiler warnings to save CPU cycles
add_compile_options("-Wno-#warnings" "-Wno-unnecessary-virtual-specifier")
# Use sccache for unified caching across C++ and Rust
set(CMAKE_C_COMPILER_LAUNCHER "sccache" CACHE STRING "" FORCE)
set(CMAKE_CXX_COMPILER_LAUNCHER "sccache" CACHE STRING "" FORCE)
# Use the ultra-fast mold linker instead of LLD
add_link_options("-fuse-ld=mold")

# Disable WebKit's default Bubblewrap sandbox to prevent conflicts with Hajr
set(ENABLE_BUBBLEWRAP_SANDBOX OFF CACHE BOOL "Toggle Bubblewrap sandbox support" FORCE)
# -------------------------------
project(WebKit)

# Remove this cmake_policy() after upgrading cmake_minimum_required() to 3.20.
if (${CMAKE_VERSION} VERSION_GREATER_EQUAL "3.20")
    cmake_policy(SET CMP0116 OLD)
endif ()

# -----------------------------------------------------------------------------
# Common configuration
#------------------------------------------------------------------------------
set(CMAKE_MODULE_PATH "${CMAKE_SOURCE_DIR}/Source/cmake")
include(WebKitCommon)

# -----------------------------------------------------------------------------
# Enable API unit tests and create a target for the test runner
# -----------------------------------------------------------------------------
if (ENABLE_API_TESTS)
    enable_testing()
endif ()

# --- Zawra z-runtime event loop integration for WTF ---
# Declare before add_subdirectory(Source) so Source/cmake/OptionsWPE.cmake sees the default ON.
option(ZAWRA_USE_ZRUNTIME_LOOP "Drive WTF GLib RunLoop/GSocketMonitor polling and timers through z-runtime C ABI" ON)
option(ZAWRA_USE_PURE_ZRUNTIME_LOOP "Use pure z-runtime RunLoop without GLib GMainContext polling" OFF)
option(ZAWRA_SKIA_VULKAN "Enable pure-Vulkan Skia backend via z-graphics" OFF)
if (ZAWRA_SKIA_VULKAN)
    add_compile_definitions(ZAWRA_SKIA_VULKAN=1)
endif ()
set(ZAWRA_ZRUNTIME_INCLUDE_DIR "${CMAKE_SOURCE_DIR}/../../dependencies/z-runtime/include" CACHE PATH "Path to z-runtime include directory")
set(ZAWRA_ZRUNTIME_LIBRARY "${CMAKE_SOURCE_DIR}/../../dependencies/z-runtime/zig-out/lib/libz_runtime.a" CACHE FILEPATH "Path to libz_runtime.a")

# -----------------------------------------------------------------------------
# Add module directories
# -----------------------------------------------------------------------------
add_subdirectory(Source)

if (ZAWRA_USE_PURE_ZRUNTIME_LOOP AND NOT ZAWRA_USE_ZRUNTIME_LOOP)
    message(FATAL_ERROR "Zawra: ZAWRA_USE_PURE_ZRUNTIME_LOOP requires ZAWRA_USE_ZRUNTIME_LOOP=ON.")
endif ()

if (ZAWRA_USE_ZRUNTIME_LOOP AND TARGET WTF)
    if (EXISTS "${ZAWRA_ZRUNTIME_INCLUDE_DIR}/z_runtime.h" AND EXISTS "${ZAWRA_ZRUNTIME_LIBRARY}")
        target_include_directories(WTF PRIVATE "${ZAWRA_ZRUNTIME_INCLUDE_DIR}")
        target_link_libraries(WTF PRIVATE "${ZAWRA_ZRUNTIME_LIBRARY}")
        target_compile_definitions(WTF PRIVATE ZAWRA_USE_ZRUNTIME_LOOP=1)
        if (ZAWRA_USE_PURE_ZRUNTIME_LOOP)
            target_compile_definitions(WTF PUBLIC ZAWRA_USE_PURE_ZRUNTIME_LOOP=1)
            message(STATUS "Zawra: enabled ZAWRA_USE_PURE_ZRUNTIME_LOOP for WTF and dependents")
        endif ()
        message(STATUS "Zawra: enabled ZAWRA_USE_ZRUNTIME_LOOP for WTF (${ZAWRA_ZRUNTIME_LIBRARY})")
    else ()
        message(FATAL_ERROR "Zawra: ZAWRA_USE_ZRUNTIME_LOOP is ON, but z-runtime header/library was not found "
                            "(include=${ZAWRA_ZRUNTIME_INCLUDE_DIR}/z_runtime.h, lib=${ZAWRA_ZRUNTIME_LIBRARY}). "
                            "Run 'zig build' in dependencies/z-runtime (or run tools/build.sh) before configuring WebKit, "
                            "or pass -DZAWRA_ZRUNTIME_INCLUDE_DIR=... and -DZAWRA_ZRUNTIME_LIBRARY=....")
    endif ()
endif ()

# -----------------------------------------------------------------------------
# Add tools
# -----------------------------------------------------------------------------
if (ENABLE_TOOLS)
    add_subdirectory(Tools)
endif ()

if (DEVELOPER_MODE)
    # add_subdirectory(PerformanceTests)
endif ()

# -----------------------------------------------------------------------------
# Print the features list last, for maximum visibility.
# -----------------------------------------------------------------------------
PRINT_WEBKIT_OPTIONS()
