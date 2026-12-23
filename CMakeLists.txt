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
option(ZIG_NO_LIB "Legacy alias for GIG_NO_LIB" OFF)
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
    "Host bootstrap target identifier matching stage1/gig0-<target>.c.gz")

set(GIG_DEFAULT_BUILD_GIGC OFF)
option(GIG_BUILD_GIGC "Also build pure-Gig compiler (gigc) during default build" ${GIG_DEFAULT_BUILD_GIGC})

set(GIG_STAGE0_OPT "-O1" CACHE STRING
    "Optimization flag used when compiling generated Stage-0 C source (e.g. -O0, -O1, -O2, -Os)")

set(GIG0_GZ "${PROJECT_SOURCE_DIR}/stage1/gig0-${GIG_HOST_TARGET}.c.gz")
set(GIG_CRT_GZ "${PROJECT_SOURCE_DIR}/stage1/compiler_rt-${GIG_HOST_TARGET}.c.gz")

if(NOT EXISTS "${GIG0_GZ}" OR NOT EXISTS "${GIG_CRT_GZ}")
  message(FATAL_ERROR
    "Missing Stage-0 C bootstrap archives for host '${GIG_HOST_TARGET}':\n"
    "  expected: ${GIG0_GZ}\n"
    "  expected: ${GIG_CRT_GZ}\n"
    "On a machine with Zig 0.17.1, generate them via:\n"
    "  zig build update-stage0 -Dstage0-targets=${GIG_HOST_TARGET}")
endif()

message(STATUS "Configuring Gig ${PROJECT_VERSION} C-only Stage-0 bootstrap for ${GIG_HOST_TARGET}")

find_package(Threads REQUIRED)

# 1. Self-contained ISO C99 gzip decompressor (`gig-gunzip`)
add_executable(gig-gunzip "${PROJECT_SOURCE_DIR}/stage1/gunzip.c")
if(NOT MSVC)
  target_compile_options(gig-gunzip PRIVATE -std=c99 -O2)
endif()

# 2. Decompress Stage-0 compiler C translation and compiler_rt
set(GIG0_C_SOURCE "${PROJECT_BINARY_DIR}/gig0.c")
set(GIG_CRT_C_SOURCE "${PROJECT_BINARY_DIR}/compiler_rt.c")

add_custom_command(
  OUTPUT "${GIG0_C_SOURCE}"
  COMMAND gig-gunzip "${GIG0_GZ}" "${GIG0_C_SOURCE}"
  DEPENDS gig-gunzip "${GIG0_GZ}"
  COMMENT "Decompressing ${GIG0_GZ} -> ${GIG0_C_SOURCE}"
  VERBATIM
)

add_custom_command(
  OUTPUT "${GIG_CRT_C_SOURCE}"
  COMMAND gig-gunzip "${GIG_CRT_GZ}" "${GIG_CRT_C_SOURCE}"
  DEPENDS gig-gunzip "${GIG_CRT_GZ}"
  COMMENT "Decompressing ${GIG_CRT_GZ} -> ${GIG_CRT_C_SOURCE}"
  VERBATIM
)

# 3. Stage-0 `gig` compiler executable (compiled directly by system C compiler)
add_executable(gig
  "${GIG0_C_SOURCE}"
  "${GIG_CRT_C_SOURCE}"
)

set_target_properties(gig PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}/bin"
  POSITION_INDEPENDENT_CODE ${GIG_PIE}
)

target_include_directories(gig PRIVATE "${PROJECT_SOURCE_DIR}/stage1")
target_link_libraries(gig PRIVATE Threads::Threads)

if(MSVC)
  target_compile_options(gig PRIVATE /Od)
  target_link_options(gig PRIVATE /STACK:0x10000000 /FORCE:MULTIPLE)
  target_link_libraries(gig PRIVATE ntdll ws2_32 version)
else()
  target_compile_options(gig PRIVATE
    -std=c99
    "${GIG_STAGE0_OPT}"
    -fno-strict-aliasing
    -fno-stack-protector
    -fno-sanitize=undefined
  )

  if(GIG_DETECTED_ARCH MATCHES "^(arm|thumb)(eb)?$" OR GIG_DETECTED_ARCH STREQUAL "hexagon" OR GIG_DETECTED_ARCH MATCHES "^powerpc(64)?(le)?$")
    target_compile_options(gig PRIVATE -ffunction-sections -fdata-sections)
  endif()

  if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
    # Workaround for GCC 10.0-15.1 union scalar replacement miscompilation (PR119085).
    if(
      (CMAKE_C_COMPILER_VERSION VERSION_GREATER_EQUAL "10.0" AND CMAKE_C_COMPILER_VERSION VERSION_LESS_EQUAL "13.4") OR
      (CMAKE_C_COMPILER_VERSION VERSION_GREATER_EQUAL "14.0" AND CMAKE_C_COMPILER_VERSION VERSION_LESS_EQUAL "14.3") OR
      (CMAKE_C_COMPILER_VERSION VERSION_GREATER_EQUAL "15.0" AND CMAKE_C_COMPILER_VERSION VERSION_LESS "15.2")
    )
      target_compile_options(gig PRIVATE -fno-tree-sra)
    endif()
    # Suppress GCC false-positive packed-member warnings on aligned C-backend fields (PR94081).
    target_compile_options(gig PRIVATE -Wno-address-of-packed-member)
  endif()

  target_link_libraries(gig PRIVATE m)

  if(APPLE)
    target_link_options(gig PRIVATE -Wl,-stack_size,0x10000000)
  elseif(MINGW)
    target_link_options(gig PRIVATE -Wl,--stack,0x10000000)
    target_link_libraries(gig PRIVATE ntdll ws2_32 version)
  else()
    target_link_options(gig PRIVATE -Wl,-z,stack-size=0x10000000)
  endif()
endif()

# 4. Pure-Gig compiler (`gigc`) built via Stage-0 `gig`
set(GIGC_OUTPUT "${PROJECT_BINARY_DIR}/bin/gigc${CMAKE_EXECUTABLE_SUFFIX}")
file(GLOB_RECURSE GIG_COMPILER_SOURCES CONFIGURE_DEPENDS "${PROJECT_SOURCE_DIR}/src/*.gig")

add_custom_command(
  OUTPUT "${GIGC_OUTPUT}"
  COMMAND "$<TARGET_FILE:gig>"
    build-exe
    -Werror
    --stack 48234496
    --cache-dir "${PROJECT_BINARY_DIR}/gigc-cache"
    --zig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
    "-femit-bin=${GIGC_OUTPUT}"
    "${PROJECT_SOURCE_DIR}/src/main.gig"
  DEPENDS gig ${GIG_COMPILER_SOURCES}
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}"
  COMMENT "Building pure-Gig compiler (${GIGC_OUTPUT}) using C-bootstrapped Stage-0 gig"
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

if(NOT GIG_NO_LIB AND NOT ZIG_NO_LIB)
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

# 6. CTest verification targets (runnable without host Zig)
include(CTest)
if(BUILD_TESTING)
  add_test(
    NAME gig-version
    COMMAND "$<TARGET_FILE:gig>" version
  )
  set_tests_properties(gig-version PROPERTIES PASS_REGULAR_EXPRESSION "^0\\.2\\.0")

  add_test(
    NAME gig-fmt-check
    COMMAND "$<TARGET_FILE:gig>" fmt --check "${PROJECT_SOURCE_DIR}/src"
  )

  add_test(
    NAME gig-ast-check
    COMMAND "$<TARGET_FILE:gig>" ast-check "${PROJECT_SOURCE_DIR}/src/main.gig"
  )

  add_test(
    NAME gig-compile-and-test
    COMMAND "$<TARGET_FILE:gig>" test -Werror
      --cache-dir "${PROJECT_BINARY_DIR}/ctest-cache"
      --zig-lib-dir "${PROJECT_SOURCE_DIR}/lib"
      "${PROJECT_SOURCE_DIR}/src/support/big_int.gig"
  )
endif()
