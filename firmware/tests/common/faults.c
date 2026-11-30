/* The armed fault (faults.h). */
#include "faults.h"

#include <string.h>

#include <zephyr/kernel.h>

static struct {
    const char *fn;
    int left; /* calls to go, counting this one; 0 when disarmed */
    enum mn_fault_kind kind;
    int status;
    size_t len;
    bool fired;
} armed;

static void arm(const char *fn, int nth, enum mn_fault_kind kind, int status, size_t len)
{
    armed.fn = fn;
    armed.left = nth;
    armed.kind = kind;
    armed.status = status;
    armed.len = len;
    armed.fired = false;
}

void mn_fault_status(const char *fn, int nth, int status)
{
    arm(fn, nth, MN_FAULT_STATUS, status, 0);
}

void mn_fault_len(const char *fn, int nth, size_t len)
{
    arm(fn, nth, MN_FAULT_LEN, 0, len);
}

void mn_fault_skip(const char *fn, int nth, int status, size_t len)
{
    arm(fn, nth, MN_FAULT_SKIP, status, len);
}

void mn_fault_delay(const char *fn, int nth, int ms)
{
    arm(fn, nth, MN_FAULT_DELAY, ms, 0);
}

void mn_fault_clear(void)
{
    arm(NULL, 0, MN_FAULT_NONE, 0, 0);
}

bool mn_fault_fired(void)
{
    return armed.fired;
}

enum mn_fault_kind mn_fault_take(const char *fn, int *status, size_t *len)
{
    if (armed.left == 0 || strcmp(armed.fn, fn) != 0) {
        return MN_FAULT_NONE;
    }
    armed.left--;
    if (armed.left != 0) {
        return MN_FAULT_NONE;
    }
    armed.fired = true;
    if (armed.kind == MN_FAULT_DELAY) {
        k_msleep(armed.status);
        return MN_FAULT_NONE; /* then the real call */
    }
    *status = armed.status;
    *len = armed.len;
    return armed.kind;
}
