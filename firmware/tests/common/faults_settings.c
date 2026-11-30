/* Fault wrappers: settings (faults.h). Generated from the prototypes in
 * the headers below; one per function, each linked with --wrap=<name>.
 * A len or skip fault reports into the call's output length, or its
 * output key ID, or its return value when that is the length. */
#include <zephyr/settings/settings.h>

#include "faults.h"

int __real_settings_save_one(const char *name, const void *value, size_t val_len);
int __wrap_settings_save_one(const char *name, const void *value, size_t val_len);

int __wrap_settings_save_one(const char *name, const void *value, size_t val_len)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("settings_save_one", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_settings_save_one(name, value, val_len);
}

int __real_settings_delete(const char *name);
int __wrap_settings_delete(const char *name);

int __wrap_settings_delete(const char *name)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("settings_delete", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_settings_delete(name);
}

int __real_settings_load_subtree_direct(const char *subtree, settings_load_direct_cb cb,
                                        void *param);
int __wrap_settings_load_subtree_direct(const char *subtree, settings_load_direct_cb cb,
                                        void *param);

int __wrap_settings_load_subtree_direct(const char *subtree, settings_load_direct_cb cb,
                                        void *param)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("settings_load_subtree_direct", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_settings_load_subtree_direct(subtree, cb, param);
}

int __real_settings_load_subtree(const char *subtree);
int __wrap_settings_load_subtree(const char *subtree);

int __wrap_settings_load_subtree(const char *subtree)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("settings_load_subtree", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_settings_load_subtree(subtree);
}
