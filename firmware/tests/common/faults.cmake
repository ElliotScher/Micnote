# Fault injection for a firmware test (faults.h). In its CMakeLists.txt:
#   include(${CMAKE_CURRENT_SOURCE_DIR}/../common/faults.cmake)
#   micnote_faults(psa fs settings opus)   # the groups it fails calls in
# Each group's calls go through a wrapper (ld --wrap) that fails when armed.
set(_MICNOTE_FAULTS_DIR ${CMAKE_CURRENT_LIST_DIR})
set(_MICNOTE_FAULTS_psa psa_import_key psa_generate_key psa_export_public_key psa_raw_key_agreement psa_key_derivation_setup psa_key_derivation_input_bytes psa_key_derivation_input_key psa_key_derivation_output_key psa_key_derivation_output_bytes psa_aead_encrypt psa_aead_decrypt psa_hash_compute psa_hash_setup psa_hash_update psa_hash_finish psa_generate_random psa_destroy_key psa_get_key_attributes psa_copy_key psa_mac_compute psa_mac_verify psa_mac_sign_setup psa_mac_update psa_mac_sign_finish)
set(_MICNOTE_FAULTS_fs fs_open fs_close fs_read fs_write fs_seek fs_truncate fs_sync fs_unlink fs_rename fs_stat fs_opendir fs_readdir fs_closedir fs_mkdir)
set(_MICNOTE_FAULTS_settings settings_save_one settings_delete settings_load_subtree_direct settings_load_subtree)
set(_MICNOTE_FAULTS_opus opus_encoder_get_size opus_encoder_init opus_encode opus_encoder_ctl)

function(micnote_faults)
  target_include_directories(app PRIVATE ${_MICNOTE_FAULTS_DIR})
  target_sources(app PRIVATE ${_MICNOTE_FAULTS_DIR}/faults.c)
  foreach(group ${ARGN})
    if(NOT DEFINED _MICNOTE_FAULTS_${group})
      message(FATAL_ERROR "micnote_faults: no group '${group}' (psa, fs, settings, opus)")
    endif()
    target_sources(app PRIVATE ${_MICNOTE_FAULTS_DIR}/faults_${group}.c)
    foreach(fn ${_MICNOTE_FAULTS_${group}})
      zephyr_link_libraries(-Wl,--wrap=${fn})
    endforeach()
  endforeach()
endfunction()
