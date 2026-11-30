/*
 * Fault injection for the firmware's tests (docs/testing.md): makes one call
 * to a library function fail, so the code's handling of that failure runs.
 *
 * A test's CMakeLists.txt includes faults.cmake and asks for the wrappers it
 * needs, by group (micnote_faults(psa fs)). The linker then sends every call
 * to those functions through a wrapper (ld's --wrap), which does the real
 * call unless a fault is armed for it.
 *
 * One fault is armed at a time, on the nth call to the named function from
 * now. That call either returns `status` without doing anything
 * (mn_fault_status); or does the real call and then reports `len` as its
 * output length or its return value (mn_fault_len), for the "it worked, but
 * gave the wrong size" cases; or does nothing, returns `status` and reports
 * `len` (mn_fault_skip), for a provider that claims what Mbed TLS wouldn't;
 * or waits, then runs (mn_fault_delay), for a slow flash.
 * Calls made inside the libraries count too, as they would on the puck.
 */
#ifndef MICNOTE_TESTS_FAULTS_H
#define MICNOTE_TESTS_FAULTS_H

#include <stdbool.h>
#include <stddef.h>

/* The nth call (1 = the next one) to `fn` from now returns `status`. */
void mn_fault_status(const char *fn, int nth, int status);

/* The nth call to `fn` from now runs, then reports `len` instead: as its
 * output length, its output key ID, or its return value when that is the
 * length (fs_read, opus_encode, ...). */
void mn_fault_len(const char *fn, int nth, size_t len);

/* The nth call to `fn` from now does nothing and returns `status`,
 * reporting `len` as mn_fault_len does where the call has such an output. */
void mn_fault_skip(const char *fn, int nth, int status, size_t len);

/* The nth call to `fn` from now waits `ms` first, then runs normally: a
 * flash that stalls. Every wrapper takes it, since the wait happens in
 * mn_fault_take. */
void mn_fault_delay(const char *fn, int nth, int ms);

/* Disarms it. Call in each test's `before` so faults never leak. */
void mn_fault_clear(void);

/* Whether the armed fault has gone off. */
bool mn_fault_fired(void);

/* For the wrappers. */
enum mn_fault_kind {
    MN_FAULT_NONE,
    MN_FAULT_STATUS,
    MN_FAULT_LEN,
    MN_FAULT_SKIP,
    MN_FAULT_DELAY,
};

/* Counts a call to `fn`: whether this one fails, and how. */
enum mn_fault_kind mn_fault_take(const char *fn, int *status, size_t *len);

#endif /* MICNOTE_TESTS_FAULTS_H */
