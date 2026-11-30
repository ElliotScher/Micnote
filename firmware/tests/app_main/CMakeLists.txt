# The app's own main.c (firmware/app/src/main.c) on native_sim, with main
# renamed so ztest can run it on a thread of its own.
cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(micnote_app_main_test)

set(MICNOTE_APP_MAIN ${CMAKE_CURRENT_SOURCE_DIR}/../../app/src/main.c)
target_sources(app PRIVATE src/main.c ${MICNOTE_APP_MAIN})
set_source_files_properties(${MICNOTE_APP_MAIN} PROPERTIES COMPILE_DEFINITIONS main=mn_app_main)
