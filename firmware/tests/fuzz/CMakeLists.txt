# libFuzzer on the puck's link (stage 7 §4.1, fuzz_frame_decode_fw): the
# real framing and dispatcher, on recordings and host slots in simulated
# flash. Clang only, on 64-bit native_sim; see docs/testing.md, "Fuzzing":
#   ZEPHYR_TOOLCHAIN_VARIANT=host/llvm west build --no-sysbuild \
#     -b native_sim/native/64 firmware/tests/fuzz -d build/fw-fuzz
#   build/fw-fuzz/zephyr/zephyr.exe corpus/ -max_total_time=60
cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(micnote_fuzz_link)

set(MICNOTE_APP_SRC ${CMAKE_CURRENT_SOURCE_DIR}/../../app/src)
set(MICNOTE_PROTO_GEN ${CMAKE_CURRENT_SOURCE_DIR}/../../../proto/gen)

target_include_directories(app PRIVATE
  ${MICNOTE_APP_SRC}/crypto ${MICNOTE_APP_SRC}/storage ${MICNOTE_APP_SRC}/proto_link
  ${MICNOTE_PROTO_GEN})
target_sources(app PRIVATE
  src/main.c
  ${MICNOTE_APP_SRC}/proto_link/dispatch.c
  ${MICNOTE_APP_SRC}/proto_link/framing.c
  ${MICNOTE_APP_SRC}/storage/recstore.c
  ${MICNOTE_APP_SRC}/storage/mnr.c
  ${MICNOTE_APP_SRC}/crypto/wrap.c
  ${MICNOTE_APP_SRC}/crypto/aead.c
  ${MICNOTE_APP_SRC}/crypto/keys.c
  ${MICNOTE_APP_SRC}/crypto/pairing.c
  ${MICNOTE_APP_SRC}/storage/hosts.c
  ${MICNOTE_PROTO_GEN}/micnote.pb.c
)
