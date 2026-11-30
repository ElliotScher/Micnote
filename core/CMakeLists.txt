cmake_minimum_required(VERSION 3.28)
# Versions move in lockstep with the firmware and app (PLAN.md section 5).
project(micnote VERSION 0.0.1 DESCRIPTION "Micnote host core" LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
# No C++ modules yet; scanning would need clang-scan-deps on clang builds.
set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
# Only mn_* (MN_API) is exported from the shared library.
set(CMAKE_C_VISIBILITY_PRESET hidden)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# Executables next to the DLL, so tests and the CLI run in place on Windows.
# An embedder (Flutter) that sets its own output directory keeps it.
if(NOT CMAKE_RUNTIME_OUTPUT_DIRECTORY)
  set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}/bin")
  set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}/bin")
endif()

option(MICNOTE_BUILD_TESTS "Build the libmicnote unit tests" OFF)
option(MICNOTE_BUILD_CLI "Build micnote-cli" OFF)
# Speech recognition (whisper.cpp): the micnote_asr target and
# `micnote-cli transcribe`. Off by default, so the app's builds (mobile
# included) and the coverage job don't carry it; stage 5 turns it on for
# phones.
option(MICNOTE_ASR "Build micnote_asr (whisper.cpp) and micnote-cli transcribe" OFF)
# The local language model (llama.cpp) for the planner: the micnote_llm
# target. Needs MICNOTE_ASR, whose ggml it shares.
option(MICNOTE_LLM "Build micnote_llm (llama.cpp)" OFF)
# The Claude backend's HTTPS client: the system's libcurl (on Debian and
# Ubuntu, libcurl4-openssl-dev; macOS has it).
option(MICNOTE_CLOUD "Build drafting with Claude (off: see below)" OFF)
option(MICNOTE_HTTPS "Build micnote_http (libcurl) and micnote-cli's Claude backend" OFF)
# micnote-cli keeps its keys in the OS keychain (hrantzsch/keychain; on Linux
# it needs libsecret-1 and glib-2.0, which bootstrap installs). Off: files only.
option(MICNOTE_KEYCHAIN "micnote-cli uses the OS keychain" ON)
# Shared on every platform: the Flutter app's build hook
# (app/packages/micnote_core/hook/build.dart) bundles it as a dynamic library,
# wrapped in a framework on iOS and macOS, and dart:ffi loads it.
option(MICNOTE_SHARED "Build libmicnote as a shared library" ON)
# libmicnote.so.0.0.1 + symlinks for system installs. The build hook turns this
# off: Android only packages plain lib<name>.so files, and an app bundle has
# no use for the symlinks.
option(MICNOTE_VERSIONED_SONAME "Give the shared library a versioned file name and soname" ON)

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")
include(sanitizers)
include(coverage)
include(warnings)
include(deps)

add_subdirectory(../proto "${CMAKE_CURRENT_BINARY_DIR}/proto")

# TF-PSA-Crypto (pinned in cmake/deps.cmake): the static library only, from
# its release archive's pre-generated sources, with its default config plus
# cmake/tfpsa/micnote_crypto_config.h (thread safety for the job queue).
set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
set(ENABLE_TESTING OFF CACHE BOOL "" FORCE)
set(GEN_FILES OFF CACHE BOOL "" FORCE)
set(TF_PSA_CRYPTO_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)
set(USE_STATIC_TF_PSA_CRYPTO_LIBRARY ON CACHE BOOL "" FORCE)
set(USE_SHARED_TF_PSA_CRYPTO_LIBRARY OFF CACHE BOOL "" FORCE)
set(TF_PSA_CRYPTO_USER_CONFIG_FILE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/tfpsa/micnote_crypto_config.h"
  CACHE FILEPATH "" FORCE)
# threading_alt.h, for MBEDTLS_THREADING_ALT on Windows: mbedtls/threading.h
# includes it from every TF-PSA-Crypto source, and the library compiles them
# in internal targets (builtin, ...) that don't see tfpsacrypto's include
# directories. So the directory's include path carries it while those
# targets are created, then goes back to what it was.
get_directory_property(micnote_saved_includes INCLUDE_DIRECTORIES)
include_directories("${CMAKE_CURRENT_SOURCE_DIR}/cmake/tfpsa")
FetchContent_MakeAvailable(tfpsacrypto)
set_directory_properties(PROPERTIES INCLUDE_DIRECTORIES "${micnote_saved_includes}")
# And for the library's users (micnote_impl, the tests).
target_include_directories(tfpsacrypto PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/cmake/tfpsa")
if(NOT WIN32)
  find_package(Threads REQUIRED)
  target_link_libraries(tfpsacrypto PUBLIC Threads::Threads)
endif()
# Linked into the shared libmicnote.
set_target_properties(tfpsacrypto PROPERTIES POSITION_INDEPENDENT_CODE ON)

include(sqlite3mc)
# The C ABI's JSON (stage 2 §4.2 allows glaze or nlohmann; nlohmann builds on
# every compiler CI uses, glaze would need proving on MSVC and Apple first).
FetchContent_MakeAvailable(nlohmann_json)

# libopus for decoding recordings (the library only: no programs, tests or
# install rules), static and position-independent for the shared libmicnote.
set(OPUS_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_SHARED_LIBRARY OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
# MSVC: opus sets its own CMAKE_MSVC_RUNTIME_LIBRARY (the DLL runtime unless
# OPUS_STATIC_RUNTIME), so it follows ours: the windows-msvc preset links the
# static runtime, the Flutter app's build the default DLL one. A mismatch
# fails at link time (__imp_floor unresolved in micnote.dll).
if(MSVC)
  if(DEFINED CMAKE_MSVC_RUNTIME_LIBRARY AND NOT CMAKE_MSVC_RUNTIME_LIBRARY MATCHES "DLL$")
    set(OPUS_STATIC_RUNTIME ON CACHE BOOL "" FORCE)
  else()
    set(OPUS_STATIC_RUNTIME OFF CACHE BOOL "" FORCE)
  endif()
endif()
FetchContent_MakeAvailable(opus)
set_target_properties(opus PROPERTIES POSITION_INDEPENDENT_CODE ON)

# The store's migrations, embedded: each store/migrations/*.sql becomes a
# {name, raw string} entry in a generated header schema.cpp includes.
file(GLOB MICNOTE_MIGRATIONS CONFIGURE_DEPENDS
  "${CMAKE_CURRENT_SOURCE_DIR}/src/store/migrations/*.sql")
list(SORT MICNOTE_MIGRATIONS)
set(_migrations_inc "")
foreach(_sql IN LISTS MICNOTE_MIGRATIONS)
  get_filename_component(_name "${_sql}" NAME)
  file(READ "${_sql}" _body)
  string(APPEND _migrations_inc
    "    Migration{.name = \"${_name}\", .sql = R\"mnsql(${_body})mnsql\"},\n")
endforeach()
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/generated/store/migrations.inc"
  CONTENT "${_migrations_inc}" @ONLY)

# The model registry's pinned manifest (models/manifest.json), embedded the
# same way, so the URLs and hashes always ship with the code that reads them.
set(MICNOTE_MANIFEST "${CMAKE_CURRENT_SOURCE_DIR}/../models/manifest.json")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${MICNOTE_MANIFEST}")
file(READ "${MICNOTE_MANIFEST}" _manifest)
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/generated/models/manifest.inc"
  CONTENT "R\"mnjson(${_manifest})mnjson\"\n" @ONLY)

# The planner's built-in connector definitions, embedded the same way.
file(GLOB MICNOTE_CONNECTORS CONFIGURE_DEPENDS
  "${CMAKE_CURRENT_SOURCE_DIR}/src/planner/connectors/*.json")
list(SORT MICNOTE_CONNECTORS)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${MICNOTE_CONNECTORS})
set(_connectors_inc "")
foreach(_json IN LISTS MICNOTE_CONNECTORS)
  file(READ "${_json}" _body)
  string(APPEND _connectors_inc "R\"mnjson(${_body})mnjson\",\n")
endforeach()
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/generated/planner/connectors.inc"
  CONTENT "${_connectors_inc}" @ONLY)

# micnote::impl: libmicnote's internals (protocol, crypto, recordings, and
# later the store, ...). A static library of its own so tests and fuzzers
# can reach symbols the shared library hides; libmicnote links it in.
add_library(micnote_impl STATIC
  src/protocol/framing.cpp
  src/protocol/client.cpp
  src/protocol/session.cpp
  src/transport/usb_serial.cpp
  src/crypto/psa.cpp
  src/crypto/pairing.cpp
  src/recording/mnr.cpp
  src/recording/reader.cpp
  src/recording/ogg_writer.cpp
  src/store/db.cpp
  src/store/schema.cpp
  src/store/repos.cpp
  src/actions/lifecycle.cpp
  src/secrets/secrets.cpp
  src/secrets/keychain.cpp
  src/time/clock_fix.cpp
  src/api/context.cpp
  src/audio/opus_decode.cpp
  src/asr/transcribe.cpp
  src/models/registry.cpp
  src/planner/schema_registry.cpp
  src/planner/action_validator.cpp
  src/planner/grammar.cpp
  src/planner/planner.cpp
  src/planner/diff.cpp
  src/api/lookups.cpp
  src/http/http.cpp
  $<$<BOOL:${WIN32}>:src/crypto/threading_win32.cpp>
  src/jobs/queue.cpp
  src/jobs/sync_job.cpp
  src/jobs/pair_job.cpp
  src/jobs/transcribe_job.cpp
  src/jobs/plan_job.cpp)
add_library(micnote::impl ALIAS micnote_impl)
target_include_directories(micnote_impl PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_include_directories(micnote_impl PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/generated")
# The C ABI's types (api/ implements micnote.h).
target_include_directories(micnote_impl PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(micnote_impl PUBLIC micnote::proto tfpsacrypto micnote::sqlite nlohmann_json::nlohmann_json
  PRIVATE micnote::warnings opus)
set_target_properties(micnote_impl PROPERTIES POSITION_INDEPENDENT_CODE ON)
# Drafting with Claude (stage 3 §4.5, §4.6): off, because Anthropic only lets
# apps use Claude through per-use API billing, and Micnote uses a cloud
# service only through a subscription the user already has. The code stays,
# built and tested by the coverage, sanitizer and lint presets, for the day a
# subscription route exists.
if(MICNOTE_CLOUD)
  target_sources(micnote_impl PRIVATE
    src/planner/redact.cpp
    src/planner/cloud.cpp
    src/planner/llm/claude_backend.cpp
    src/jobs/cloud_job.cpp)
  target_compile_definitions(micnote_impl PUBLIC MICNOTE_HAVE_CLOUD=1)
endif()

if(MICNOTE_SHARED)
  add_library(micnote SHARED)
else()
  add_library(micnote STATIC)
  target_compile_definitions(micnote PUBLIC MICNOTE_STATIC)
endif()
add_library(micnote::micnote ALIAS micnote)
target_sources(micnote PRIVATE src/version.cpp src/api/abi.cpp)
target_include_directories(micnote PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_compile_definitions(micnote
  PRIVATE MICNOTE_BUILDING "MICNOTE_VERSION_STRING=\"${PROJECT_VERSION}\"")
target_link_libraries(micnote PRIVATE micnote::impl micnote::proto micnote::warnings)
if(MICNOTE_VERSIONED_SONAME)
  set_target_properties(micnote PROPERTIES
    VERSION ${PROJECT_VERSION}
    SOVERSION ${PROJECT_VERSION_MAJOR})
endif()

if(MICNOTE_ASR)
  # whisper.cpp as a static library, with the GPU backend of stage 2 §4.2:
  # MICNOTE_ASR_GPU picks it, and becomes whisper's own GGML_* options.
  #   auto    Metal on Apple; Vulkan on Linux and Windows when the Vulkan SDK
  #           (headers, loader, glslc, SPIRV-Headers) is there, else the CPU; the CPU on
  #           Android (NEON, no OpenMP, §4.2)
  #   metal | vulkan | cuda   that one, or a configure error if it can't be
  #   off     the CPU only (CI's tests, reproducible timings)
  # The CPU backend is always there too: `micnote-cli transcribe --backend cpu`.
  set(MICNOTE_ASR_GPU "auto" CACHE STRING "Speech recognition's GPU backend: auto, metal, vulkan, cuda or off")
  set_property(CACHE MICNOTE_ASR_GPU PROPERTY STRINGS auto metal vulkan cuda off)
  set(_gpu "${MICNOTE_ASR_GPU}")
  if(_gpu STREQUAL "auto")
    if(APPLE)
      set(_gpu metal)
    elseif(ANDROID)
      set(_gpu off)
    else()
      # What ggml's Vulkan backend requires.
      find_package(Vulkan COMPONENTS glslc QUIET)
      find_package(SPIRV-Headers CONFIG QUIET)
      if(Vulkan_FOUND AND Vulkan_glslc_FOUND AND SPIRV-Headers_FOUND)
        set(_gpu vulkan)
      else()
        message(STATUS "micnote: no Vulkan SDK (headers, loader, glslc, SPIRV-Headers), so speech recognition "
                       "runs on the CPU; install it, or set MICNOTE_ASR_GPU=cuda for NVIDIA")
        set(_gpu off)
      endif()
    endif()
  endif()
  if(NOT _gpu MATCHES "^(metal|vulkan|cuda|off)$")
    message(FATAL_ERROR "MICNOTE_ASR_GPU must be auto, metal, vulkan, cuda or off, not '${_gpu}'")
  endif()
  if(_gpu STREQUAL "metal" AND NOT APPLE)
    message(FATAL_ERROR "MICNOTE_ASR_GPU=metal needs macOS or iOS")
  endif()
  foreach(_backend metal vulkan cuda)
    string(TOUPPER "${_backend}" _upper)
    if(_gpu STREQUAL _backend)
      set(GGML_${_upper} ON CACHE BOOL "" FORCE)
    else()
      set(GGML_${_upper} OFF CACHE BOOL "" FORCE)
    endif()
  endforeach()
  if(ANDROID)
    set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
  endif()
  # x86-64: AVX2 (any CPU since about 2013-2015), asked for by name. ggml's
  # default is -march=native, which isn't portable, and which it or a compiler
  # wrapper drops without a word (SOURCE_DATE_EPOCH, Nix's
  # NIX_ENFORCE_NO_NATIVE), leaving speech recognition about 6 times slower.
  # Pass -DGGML_AVX2=OFF etc. for an older CPU. Other processors keep ggml's
  # defaults.
  if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64|amd64)$" AND NOT CMAKE_OSX_ARCHITECTURES)
    set(GGML_NATIVE OFF CACHE BOOL "")
    foreach(_isa SSE42 AVX AVX2 FMA F16C BMI2)
      set(GGML_${_isa} ON CACHE BOOL "")
    endforeach()
  endif()
  message(STATUS "micnote: speech recognition backend: ${_gpu} (plus the CPU)")
  set(WHISPER_BUILD_TESTS OFF CACHE BOOL "" FORCE)
  set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
  set(WHISPER_BUILD_SERVER OFF CACHE BOOL "" FORCE)
  # Static: ggml's own BUILD_SHARED_LIBS option would turn it on. One
  # self-contained CLI, and no libwhisper/libggml to ship beside the app's
  # library; static ggml links the chosen backend in and registers it. (Every
  # other dependency picks static or shared itself, and libmicnote asks for
  # SHARED explicitly, so the cache value is left off.)
  set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
  FetchContent_MakeAvailable(whispercpp)
  add_library(micnote_asr STATIC src/asr/whisper_engine.cpp)
  add_library(micnote::asr ALIAS micnote_asr)
  target_link_libraries(micnote_asr PUBLIC micnote::impl PRIVATE whisper micnote::warnings)
  target_compile_definitions(micnote_asr PUBLIC MICNOTE_HAVE_ASR=1)
endif()

if(MICNOTE_LLM)
  if(NOT TARGET ggml)
    message(FATAL_ERROR "MICNOTE_LLM needs MICNOTE_ASR=ON: they share whisper.cpp's ggml")
  endif()
  # The library only, on the ggml whisper.cpp just added.
  foreach(_part COMMON TESTS TOOLS EXAMPLES SERVER APP UI)
    set(LLAMA_BUILD_${_part} OFF CACHE BOOL "" FORCE)
  endforeach()
  FetchContent_MakeAvailable(llamacpp)
  add_library(micnote_llm STATIC src/planner/llm/llama_backend.cpp)
  add_library(micnote::llm ALIAS micnote_llm)
  target_link_libraries(micnote_llm PUBLIC micnote::impl PRIVATE llama micnote::warnings)
  target_compile_definitions(micnote_llm PUBLIC MICNOTE_HAVE_LLM=1)
endif()

# Under coverage, whisper.cpp, llama.cpp and ggml are built optimized and
# uninstrumented: gcovr.cfg doesn't count them, and the model tests the
# coverage job runs would be far too slow at -O0 and with their debug checks.
# (--coverage is taken out, not countered: gcc expands it after every other
# flag, so a later -fno-profile-arcs loses.)
if(MICNOTE_COVERAGE)
  foreach(_dep ggml ggml-base ggml-cpu whisper llama)
    if(TARGET ${_dep})
      get_target_property(_opts ${_dep} COMPILE_OPTIONS)
      if(_opts)
        list(REMOVE_ITEM _opts --coverage)
        set_target_properties(${_dep} PROPERTIES COMPILE_OPTIONS "${_opts}")
      endif()
      target_compile_options(${_dep} PRIVATE -O2)
      target_compile_definitions(${_dep} PRIVATE NDEBUG)
    endif()
  endforeach()
endif()

if(MICNOTE_HTTPS)
  find_package(CURL 7.85 REQUIRED)  # 7.85: CURLOPT_PROTOCOLS_STR
  add_library(micnote_http STATIC src/http/https_client.cpp)
  add_library(micnote::http ALIAS micnote_http)
  target_link_libraries(micnote_http PUBLIC micnote::impl PRIVATE CURL::libcurl micnote::warnings)
  target_compile_definitions(micnote_http PUBLIC MICNOTE_HAVE_HTTPS=1)
endif()

if(MICNOTE_BUILD_CLI)
  add_subdirectory(cli)
endif()
if(MICNOTE_BUILD_TESTS)
  add_subdirectory(bench)
  enable_testing()
  add_subdirectory(tests)
endif()
if(MICNOTE_FUZZ)
  add_subdirectory(fuzz)
endif()
