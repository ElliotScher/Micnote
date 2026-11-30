/*
 * libmicnote C ABI: the only interface the Flutter app (dart:ffi) and other
 * hosts use. Plain C, opaque handles and UTF-8 JSON payloads, so it stays
 * stable across compilers. ffigen generates the Dart bindings,
 * app/packages/micnote_core/lib/src/bindings.dart, from this file.
 *
 * Stage 2 §4.7: one context per process; requests are JSON method calls
 * ("recordings.list@1", ...). Nothing here throws, and every entry point is
 * thread-safe.
 */
#ifndef MICNOTE_H
#define MICNOTE_H

/* A C header: C++-only advice (constexpr, enum class, <cstdint>) can't apply. */
/* clang-format off */
/* NOLINTBEGIN(modernize-deprecated-headers,cppcoreguidelines-macro-usage,cppcoreguidelines-use-enum-class,modernize-use-using,performance-enum-size,cppcoreguidelines-macro-to-enum,modernize-macro-to-enum) */
/* clang-format on */

#include <stddef.h>
#include <stdint.h>

#if defined(MICNOTE_STATIC)
#define MN_API
#elif defined(_WIN32)
#if defined(MICNOTE_BUILDING)
#define MN_API __declspec(dllexport)
#else
#define MN_API __declspec(dllimport)
#endif
#else
#define MN_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Bumped on any incompatible change to this header. */
#define MN_ABI_VERSION 2

typedef struct mn_context mn_context;

/* Status codes. A fixed-width integer rather than an enum: the size of a C
 * enum is up to the compiler, and FFI callers (Dart) must know it. */
typedef int32_t mn_status;
enum {
  MN_OK = 0,
  MN_E_INVALID = 1,   /* bad arguments, unknown method, malformed JSON */
  MN_E_IO = 2,        /* the data directory, the database, a file */
  MN_E_CRYPTO = 3,    /* a secret or key problem, a wrong database key */
  MN_E_NOT_FOUND = 4, /* no such recording, device, ... */
  MN_E_BUSY = 5,
  MN_E_DEVICE = 6,
  MN_E_MODEL = 7,
  MN_E_CANCELLED = 8,
  MN_E_INTERNAL = 99 /* a bug: please report it */
};

/*
 * Secrets the core needs ("db_key", "host.key", "pucks/<device id>.link")
 * are kept by the host app, in the platform's secure storage. ABI 2: the
 * host hands all of them over in mn_config, and the core keeps them in
 * memory (a callback the core's threads could call wouldn't work from Dart,
 * which can't answer another thread synchronously). When the core creates,
 * changes or removes one (pairing makes a link key, say), it emits
 * {"type":"secrets.changed","names":[...]}: names only, never values. The
 * host then calls mn_call("secrets.get@1", {"name": ...}), which answers
 * {"name": ..., "value": base64 or null if removed}, and saves it.
 */
typedef struct mn_secret {
  const char *name;
  const uint8_t *data;
  size_t len;
} mn_secret;

/* Events (JSON), called on core threads; may be NULL. See mn_config.flags
 * for who owns event_json. */
typedef void (*mn_event_fn)(void *user_data, const char *event_json);

typedef struct mn_config {
  /* UTF-8 paths, copied by mn_context_create. data_dir is created if need
   * be and holds the database and recordings; models_dir holds the model
   * files (named as in models/manifest.json's URLs), data_dir/models if
   * NULL. */
  const char *data_dir;
  const char *models_dir;
  /* Every secret the host keeps for the core, copied by mn_context_create.
   * "db_key" must be there: 32 random bytes the host makes the first time
   * and saves before calling mn_context_create (so the database can never be
   * left with a key nobody stored). MN_E_CRYPTO without it. */
  const mn_secret *secrets;
  size_t secret_count;
  mn_event_fn on_event;
  void *user_data;
  /* MN_EVENTS_OWNED: each event_json is a copy the host frees with mn_free,
   * so it can be read after on_event returns (a Dart NativeCallable.listener
   * runs later, on its own isolate). Without it, event_json is only valid
   * during the call. */
  uint32_t flags;
} mn_config;

#define MN_EVENTS_OWNED 1u

/*
 * libmicnote's version as "MAJOR.MINOR.PATCH". The string has static storage
 * duration: never free it.
 */
MN_API const char *mn_version(void);

/* MN_ABI_VERSION as this library was built: a host checks it matches. */
MN_API uint32_t mn_abi_version(void);

/*
 * Opens the store in config->data_dir with the db_key in config->secrets,
 * and returns a context. On failure *out is NULL and the status says why:
 * MN_E_CRYPTO without a 32-byte db_key, or for a database it can't open.
 */
MN_API mn_status mn_context_create(const mn_config *config, mn_context **out);

/* Closes the store. NULL is a no-op. */
MN_API void mn_context_destroy(mn_context *ctx);

/*
 * Calls `method` with `params_json` (NULL means {}). *result_json receives a
 * JSON object to free with mn_free: the result on MN_OK, or
 * {"error":{"code":"...","message":"..."}} otherwise. Among the methods:
 * "recordings.audio@1" {"recording": ID} -> {path, duration_ms}, the audio
 * decrypted to a temporary .opus in data_dir/playback, for playing: one at a
 * time, and the folder is emptied when the context opens and closes.
 * "actions.move@1" {"action": ID, "move": ..., "rev": N, "draft"?, "result"?,
 * "error"?}: one step of an action's life (edit, confirm, cancel, start,
 * wait, send, recall, succeed, fail, fail_retryable, retry, reopen, undo,
 * discard; core/src/actions/lifecycle.hpp). rev is the revision the host is
 * showing, and a stale one is refused; confirm checks the draft in full.
 * Emits action.changed.
 */
MN_API mn_status mn_call(mn_context *ctx, const char *method, const char *params_json,
                         char **result_json);

/*
 * Queues a long-running job and returns at once with its id in *job_id:
 *   "sync.run@1"        {"usb": PORT}      sync the puck on that port
 *   "devices.pair@1"    {"usb": PORT, "name": ...}  pair with a puck in its pairing
 *                       window (events pairing.sas, device.paired)
 *   "transcribe.run@1"  {"recording": ID}  (builds with a speech engine)
 *   "planner.plan@1"    {"recording": ID}  (hosts with a language model)
 * Progress and the outcome arrive as events: job.progress, job.done,
 * job.failed (with retry_at), job.cancelled. On an error *job_id is 0 and
 * *error_json (if not NULL) receives an error object to free with mn_free.
 */
MN_API mn_status mn_submit(mn_context *ctx, const char *method, const char *params_json,
                           uint64_t *job_id, char **error_json);

/* Cancels a queued or running job. MN_E_NOT_FOUND if it's neither. */
MN_API mn_status mn_cancel(mn_context *ctx, uint64_t job_id);

/* Frees a string the library returned. NULL is a no-op. */
MN_API void mn_free(void *p);

#ifdef __cplusplus
}
#endif

/* clang-format off */
/* NOLINTEND(modernize-deprecated-headers,cppcoreguidelines-macro-usage,cppcoreguidelines-use-enum-class,modernize-use-using,performance-enum-size,cppcoreguidelines-macro-to-enum,modernize-macro-to-enum) */
/* clang-format on */

#endif /* MICNOTE_H */
