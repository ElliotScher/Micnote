cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(micnote_recorder_test)

set(MICNOTE_APP_SRC ${CMAKE_CURRENT_SOURCE_DIR}/../../app/src)

target_include_directories(app PRIVATE
  ${MICNOTE_APP_SRC} ${MICNOTE_APP_SRC}/audio ${MICNOTE_APP_SRC}/crypto ${MICNOTE_APP_SRC}/storage
  ${CMAKE_CURRENT_SOURCE_DIR}/../common)
target_sources(app PRIVATE
  src/main.c
  ${MICNOTE_APP_SRC}/recorder.c
  ${MICNOTE_APP_SRC}/audio/preproc.c
  ${MICNOTE_APP_SRC}/audio/encoder.c
  ${MICNOTE_APP_SRC}/audio/pipeline.c
  ${MICNOTE_APP_SRC}/storage/policy.c
  ${MICNOTE_APP_SRC}/storage/recstore.c
  ${MICNOTE_APP_SRC}/storage/mnr.c
  ${MICNOTE_APP_SRC}/crypto/wrap.c
  ${MICNOTE_APP_SRC}/crypto/aead.c
)

# Failing or stalling calls on purpose (../common/faults.h).
include(${CMAKE_CURRENT_SOURCE_DIR}/../common/faults.cmake)
micnote_faults(psa fs opus)
