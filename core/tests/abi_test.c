/*
 * The C ABI from C (stage 2: "ABI tests in C, so the header is guaranteed
 * to be pure C"). abi_test.cpp runs these and reports any failure.
 */
#include <micnote.h>

#include <stdio.h>
#include <string.h>

static int events;
static void on_event(void *ud, const char *json) {
  (void)ud;
  if (strstr(json, "\"type\"") != NULL) {
    events++;
  }
}

#define CHECK(cond)                                                     \
  do {                                                                  \
    if (!(cond)) {                                                      \
      (void)snprintf(msg, cap, "%s:%d: %s", __FILE__, __LINE__, #cond); \
      return 1;                                                         \
    }                                                                   \
  } while (0)

int mn_abi_c_test(const char *data_dir, char *msg, size_t cap) {
  /* What the host keeps in secure storage: the database key it made. */
  uint8_t db_key[32];
  mn_secret secrets[2];
  mn_config config;
  mn_context *ctx = NULL;
  char *out = NULL;
  size_t i = 0;

  for (i = 0; i < sizeof(db_key); ++i) {
    db_key[i] = (uint8_t)i;
  }
  memset(&config, 0, sizeof(config));
  CHECK(mn_abi_version() == MN_ABI_VERSION);
  CHECK(MN_ABI_VERSION == 2);
  CHECK(strlen(mn_version()) >= 5);

  /* Bad arguments. */
  CHECK(mn_context_create(NULL, &ctx) == MN_E_INVALID && ctx == NULL);
  CHECK(mn_context_create(&config, NULL) == MN_E_INVALID);
  CHECK(mn_context_create(&config, &ctx) == MN_E_INVALID && ctx == NULL);

  config.data_dir = data_dir;
  config.on_event = on_event;
  /* No db_key: the host must make and save one first. */
  CHECK(mn_context_create(&config, &ctx) == MN_E_CRYPTO && ctx == NULL);
  secrets[0].name = "db_key";
  secrets[0].data = db_key;
  secrets[0].len = sizeof(db_key);
  secrets[1].name = "host.key";
  secrets[1].data = (const uint8_t *)"\x01\x02";
  secrets[1].len = 2;
  config.secrets = secrets;
  config.secret_count = 2;
  CHECK(mn_context_create(&config, &ctx) == MN_OK && ctx != NULL);

  /* The host reads back what it would save. */
  CHECK(mn_call(ctx, "secrets.get@1", "{\"name\":\"host.key\"}", &out) == MN_OK);
  CHECK(strstr(out, "\"value\":\"AQI=\"") != NULL);
  mn_free(out);
  CHECK(mn_call(ctx, "secrets.get@1", "{\"name\":\"pucks/x.link\"}", &out) == MN_OK);
  CHECK(strstr(out, "\"value\":null") != NULL);
  mn_free(out);

  CHECK(mn_call(ctx, "recordings.list@1", NULL, &out) == MN_OK);
  CHECK(strcmp(out, "{\"recordings\":[]}") == 0);
  mn_free(out);

  CHECK(mn_call(ctx, "settings.set@1", "{\"key\":\"language\",\"value\":\"en\"}", &out) == MN_OK);
  mn_free(out);
  CHECK(mn_call(ctx, "settings.get@1", "{\"key\":\"language\"}", &out) == MN_OK);
  CHECK(strstr(out, "\"value\":\"en\"") != NULL);
  mn_free(out);

  CHECK(mn_call(ctx, "recordings.get@1", "{\"id\":42}", &out) == MN_E_NOT_FOUND);
  CHECK(strstr(out, "\"code\":\"not_found\"") != NULL);
  mn_free(out);
  CHECK(mn_call(ctx, "no.such@1", "{}", &out) == MN_E_INVALID);
  CHECK(strstr(out, "unknown_method") != NULL);
  mn_free(out);
  CHECK(mn_call(ctx, NULL, "{}", &out) == MN_E_INVALID && out != NULL);
  mn_free(out);
  CHECK(mn_call(NULL, "recordings.list@1", "{}", &out) == MN_E_INVALID);
  mn_free(out);
  CHECK(mn_call(ctx, "recordings.list@1", "{}", NULL) == MN_E_INVALID);
  /* Jobs: queued at once; refused with an error object. */
  {
    uint64_t job = 7;
    char *err = NULL;
    CHECK(mn_submit(ctx, "sync.run@1", "{\"usb\":\"/dev/micnote-nowhere\"}", &job, &err) == MN_OK);
    CHECK(job > 0 && err == NULL);
    CHECK(mn_submit(ctx, "sync.run@1", "{}", &job, &err) == MN_E_INVALID);
    CHECK(job == 0 && err != NULL && strstr(err, "invalid_params") != NULL);
    mn_free(err);
    CHECK(mn_submit(ctx, "sync.run@1", NULL, &job, NULL) == MN_E_INVALID);
    CHECK(mn_submit(ctx, NULL, "{}", &job, &err) == MN_E_INVALID && err != NULL);
    mn_free(err);
    CHECK(mn_submit(NULL, "sync.run@1", "{}", &job, NULL) == MN_E_INVALID && job == 0);
    CHECK(mn_submit(ctx, "sync.run@1", "{}", NULL, &err) == MN_E_INVALID);
    mn_free(err);
    CHECK(mn_submit(ctx, "sync.run@1", "{}", NULL, NULL) == MN_E_INVALID);
    CHECK(mn_cancel(ctx, 987654) == MN_E_NOT_FOUND);
    CHECK(mn_cancel(NULL, 1) == MN_E_INVALID);
  }
  mn_context_destroy(ctx);
  mn_context_destroy(NULL);
  mn_free(NULL);

  /* Reopened with the same stored key: the settings are still there. */
  CHECK(mn_context_create(&config, &ctx) == MN_OK);
  CHECK(mn_call(ctx, "settings.get@1", "{\"key\":\"language\"}", &out) == MN_OK);
  CHECK(strstr(out, "\"en\"") != NULL);
  mn_free(out);
  /* models_dir defaults to data_dir/models; given, it's where models are. */
  CHECK(mn_call(ctx, "models.list@1", NULL, &out) == MN_OK);
  CHECK(strstr(out, "/models\"") != NULL || strstr(out, "\\\\models\"") != NULL);
  mn_free(out);
  mn_context_destroy(ctx);
  config.models_dir = "/opt/micnote-test-models";
  CHECK(mn_context_create(&config, &ctx) == MN_OK);
  CHECK(mn_call(ctx, "models.list@1", NULL, &out) == MN_OK);
  CHECK(strstr(out, "\"models_dir\":\"/opt/micnote-test-models\"") != NULL);
  mn_free(out);
  mn_context_destroy(ctx);

  /* Another key for the same database: refused as a crypto error. */
  db_key[0] ^= 1U;
  CHECK(mn_context_create(&config, &ctx) == MN_E_CRYPTO && ctx == NULL);
  /* A key of the wrong size, a secret without a name. */
  secrets[0].len = 16;
  CHECK(mn_context_create(&config, &ctx) == MN_E_CRYPTO && ctx == NULL);
  secrets[1].name = NULL;
  CHECK(mn_context_create(&config, &ctx) == MN_E_INVALID && ctx == NULL);
  (void)events;
  return 0;
}
