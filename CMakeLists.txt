cmake_minimum_required(VERSION 3.15)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE "Release" CACHE STRING
      "Choose the type of build, options are: Debug Release RelWithDebInfo MinSizeRel." FORCE)
endif()

project(gig
  VERSION 0.2.0
  DESCRIPTION "Gig: a memory-safe runtime-less systems programming language with coroutines"
  HOMEPAGE_URL "https://gig-lang.org"
  LANGUAGES C
)

option(GIG_NO_LIB "Skip copying lib/ files to install prefix" OFF)
option(GIG_FLAT "Install files in flat archive layout (<prefix>/gig, <prefix>/lib)" OFF)
option(GIG_PIE "Produce a position-independent Stage-0 gig executable" ${CMAKE_POSITION_INDEPENDENT_CODE})

# Detect host OS and CPU for Stage-0 C bootstrap archive selection.
string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}" GIG_DETECTED_OS)
if(GIG_DETECTED_OS STREQUAL "darwin")
  set(GIG_DETECTED_OS "macos")
elseif(GIG_DETECTED_OS STREQUAL "android")
  set(GIG_DETECTED_OS "linux")
endif()

string(TOLOWER "${CMAKE_HOST_SYSTEM_PROCESSOR}" GIG_DETECTED_ARCH)
if(GIG_DETECTED_ARCH STREQUAL "amd64" OR GIG_DETECTED_ARCH STREQUAL "x64")
  set(GIG_DETECTED_ARCH "x86_64")
elseif(GIG_DETECTED_ARCH STREQUAL "arm64")
  set(GIG_DETECTED_ARCH "aarch64")
endif()

set(GIG_HOST_TARGET "${GIG_DETECTED_ARCH}-${GIG_DETECTED_OS}" CACHE STRING
    "Host target identifier (<arch>-<os>)")

set(GIG_DEFAULT_BUILD_GIGC OFF)
option(GIG_BUILD_GIGC "Also self-compile live src/main.gig -> gigc during default build" ${GIG_DEFAULT_BUILD_GIGC})

set(GIG_STAGE0_OPT "-O1" CACHE STRING
    "Optimization flag used when compiling pure-Gig C11 bootstrap shards (e.g. -O0, -O1, -O2, -Os)")

set(GIG0_HDR_GZ "${PROJECT_SOURCE_DIR}/stage1/gig0_common.h.gz")
if(NOT EXISTS "${GIG0_HDR_GZ}")
  message(FATAL_ERROR "Missing pure-Gig C11 bootstrap header archive: ${GIG0_HDR_GZ}")
endif()

message(STATUS "Configuring Gig ${PROJECT_VERSION} 64-shard pure-Gig C11 bootstrap")

find_package(Threads REQUIRED)

# 1. Self-contained ISO C99 gzip decompressor (`gig-gunzip`)
if(CMAKE_CROSSCOMPILING)
  find_program(GIG_HOST_CC NAMES cc gcc clang REQUIRED)
  set(GIG_GUNZIP_CMD "${PROJECT_BINARY_DIR}/gig-gunzip-host")
  execute_process(
    COMMAND "${GIG_HOST_CC}" -std=c99 -O2 -o "${GIG_GUNZIP_CMD}" "${PROJECT_SOURCE_DIR}/stage1/gunzip.c"
    RESULT_VARIABLE _gunzip_rc
  )
  if(NOT _gunzip_rc EQUAL 0)
    message(FATAL_ERROR "Failed to build host gig-gunzip with ${GIG_HOST_CC}")
  endif()
  set(GIG_GUNZIP_DEP "${GIG_GUNZIP_CMD}")
else()
  add_executable(gig-gunzip "${PROJECT_SOURCE_DIR}/stage1/gunzip.c")
  if(NOT MSVC)
    target_compile_options(gig-gunzip PRIVATE -std=c99 -O2)
  endif()
  set(GIG_GUNZIP_CMD gig-gunzip)
  set(GIG_GUNZIP_DEP gig-gunzip)
endif()

# 2. Decompress shared header (`gig0_common.h`) and 64 C11 translation unit shards (`gig0_s00.c .. gig0_s63.c`)
set(GIG0_GEN_DIR "${PROJECT_BINARY_DIR}/gig0_src")
file(MAKE_DIRECTORY "${GIG0_GEN_DIR}")

set(GIG0_HDR_OUT "${GIG0_GEN_DIR}/gig0_common.h")
add_custom_command(
  OUTPUT "${GIG0_HDR_OUT}"
  COMMAND ${GIG_GUNZIP_CMD} "${GIG0_HDR_GZ}" "${GIG0_HDR_OUT}"
  DEPENDS ${GIG_GUNZIP_DEP} "${GIG0_HDR_GZ}"
  COMMENT "Decompressing gig0_common.h"
  VERBATIM
)

set(GIG0_SHARD_SOURCES "")
foreach(_idx RANGE 0 63)
  if(_idx LESS 10)
    set(_tag "0${_idx}")
  else()
    set(_tag "${_idx}")
  endif()
  set(_sh_gz "${PROJECT_SOURCE_DIR}/stage1/gig0_s${_tag}.c.gz")
  set(_sh_c  "${GIG0_GEN_DIR}/gig0_s${_tag}.c")
  add_custom_command(
    OUTPUT "${_sh_c}"
    COMMAND ${GIG_GUNZIP_CMD} "${_sh_gz}" "${_sh_c}"
    DEPENDS ${GIG_GUNZIP_DEP} "${_sh_gz}" "${GIG0_HDR_OUT}"
    COMMENT "Decompressing gig0_s${_tag}.c"
    VERBATIM
  )
  list(APPEND GIG0_SHARD_SOURCES "${_sh_c}")
endforeach()

# 3. Bootstrapped `gig` compiler executable (all 64 shards compiled in parallel across CPU cores)
add_executable(gig ${GIG0_SHARD_SOURCES})

set_target_properties(gig PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}/bin"
  POSITION_INDEPENDENT_CODE ${GIG_PIE}
)

target_include_directories(gig PRIVATE "${GIG0_GEN_DIR}")
target_link_libraries(gig PRIVATE Threads::Threads)

if(MSVC)
  target_compile_options(gig PRIVATE /std:c11 /Od)
  target_link_options(gig PRIVATE /STACK:0x4000000)
  target_link_libraries(gig PRIVATE ntdll ws2_32 version)
else()
  target_compile_options(gig PRIVATE
    -std=c11
    "${GIG_STAGE0_OPT}"
    -fno-strict-aliasing
    -Wno-unused-label
    -Wno-unused-variable
    -Wno-unused-but-set-variable
    -Wno-unused-parameter
    -Wno-unused-function
    -Wno-type-limits
    -Wno-sign-compare
    -Wno-missing-braces
    -Wno-missing-field-initializers
    -Wno-main
  )

  target_link_libraries(gig PRIVATE m)

  if(APPLE)
    target_link_options(gig PRIVATE -Wl,-stack_size,0x4000000)
  elseif(MINGW)
    target_link_options(gig PRIVATE -Wl,--stack,0x4000000)
    target_link_libraries(gig PRIVATE ntdll ws2_32 version)
  else()
    target_link_options(gig PRIVATE -Wl,-z,stack-size=0x4000000)
  endif()
endif()

# 4. Self-compiled compiler (`gigc`) rebuilt from live `src/*.gig` + `lib/std`
set(GIGC_OUTPUT "${PROJECT_BINARY_DIR}/bin/gigc${CMAKE_EXECUTABLE_SUFFIX}")
file(GLOB_RECURSE GIG_COMPILER_SOURCES CONFIGURE_DEPENDS "${PROJECT_SOURCE_DIR}/src/*.gig")

add_custom_command(
  OUTPUT "${GIGC_OUTPUT}"
  COMMAND "$<TARGET_FILE:gig>"
    build-exe
    -O ReleaseFast
    --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
    "-femit-bin=${GIGC_OUTPUT}"
    "${PROJECT_SOURCE_DIR}/src/main.gig"
  DEPENDS gig ${GIG_COMPILER_SOURCES}
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}"
  COMMENT "Self-compiling pure-Gig compiler (${GIGC_OUTPUT}) from live src/*.gig"
  VERBATIM
)

if(GIG_BUILD_GIGC)
  add_custom_target(gigc ALL DEPENDS "${GIGC_OUTPUT}")
else()
  add_custom_target(gigc DEPENDS "${GIGC_OUTPUT}")
endif()

# 5. Installation rules
if(GIG_FLAT)
  set(GIG_INSTALL_BINDIR ".")
  set(GIG_INSTALL_LIBDIR "lib")
  install(FILES "${PROJECT_SOURCE_DIR}/LICENSE" "${PROJECT_SOURCE_DIR}/README.md" DESTINATION ".")
else()
  set(GIG_INSTALL_BINDIR "bin")
  set(GIG_INSTALL_LIBDIR "lib/gig")
endif()

install(TARGETS gig RUNTIME DESTINATION "${GIG_INSTALL_BINDIR}")

if(GIG_BUILD_GIGC)
  install(PROGRAMS "${GIGC_OUTPUT}" DESTINATION "${GIG_INSTALL_BINDIR}")
endif()

if(NOT GIG_NO_LIB)
  install(DIRECTORY "${PROJECT_SOURCE_DIR}/lib/"
    DESTINATION "${GIG_INSTALL_LIBDIR}"
    PATTERN "*.expect" EXCLUDE
    PATTERN "*.input" EXCLUDE
    PATTERN "*.lzma" EXCLUDE
    PATTERN "*.xz" EXCLUDE
    PATTERN "*.tzif" EXCLUDE
    PATTERN "*.tar" EXCLUDE
    PATTERN "*.zip" EXCLUDE
    PATTERN "*.idx" EXCLUDE
    PATTERN "*.pack" EXCLUDE
    PATTERN "README.md" EXCLUDE
  )
endif()

# 6. CTest verification targets (runnable with PATH=/usr/bin:/bin, zero host Zig)
include(CTest)
if(BUILD_TESTING)
  add_test(
    NAME gig-version
    COMMAND "$<TARGET_FILE:gig>" version
  )
  set_tests_properties(gig-version PROPERTIES PASS_REGULAR_EXPRESSION "^0\\.2\\.0")

  add_test(
    NAME gig-fmt-check
    COMMAND "$<TARGET_FILE:gig>" fmt --check "${PROJECT_SOURCE_DIR}/src" "${PROJECT_SOURCE_DIR}/lib"
  )

  add_test(
    NAME gig-ast-check
    COMMAND "$<TARGET_FILE:gig>" ast-check "${PROJECT_SOURCE_DIR}/src/main.gig"
  )

  add_test(
    NAME gig-compile-and-test
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/support/big_int.gig"
  )

  add_test(
    NAME gig-test-check
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/Gig/Check.gig"
  )

  add_test(
    NAME gig-test-lower
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/Gig/Lower.gig"
  )

  add_test(
    NAME gig-test-link-c
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/link/C.gig"
  )

  add_test(
    NAME gig-test-compilation
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --gig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/Compilation.gig"
  )
endif()
