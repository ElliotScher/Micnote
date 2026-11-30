// What the C ABI's mn_context is (stage 2 §4.1, §4.7): the store, the
// secrets the host provides, and the event callback. The JSON methods live
// in context.cpp; abi.cpp is only the extern "C" shell around them.
#pragma once

#include <micnote.h>

#include <chrono>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>

#include "api/lookups.hpp"
#include "http/http.hpp"
#if defined(MICNOTE_HAVE_CLOUD)
#include "jobs/cloud_job.hpp"
#endif
#include "jobs/pair_job.hpp"
#include "jobs/plan_job.hpp"
#include "jobs/queue.hpp"
#include "jobs/sync_job.hpp"
#include "jobs/transcribe_job.hpp"
#include "models/registry.hpp"
#include "secrets/secrets.hpp"
#include "store/db.hpp"

namespace micnote::api {

struct ApiError {
  mn_status status = MN_E_INTERNAL;
  // Stable, for programs: "not_found", "invalid_params", ...
  std::string code;
  // For people and logs.
  std::string message;
};

// What a host can plug in beyond mn_config (C++ hosts: the CLI, tests).
struct ContextOptions {
  // How sync.run opens a port; USB serial when empty.
  jobs::Opener open;
  // A speech engine; without one, transcribe.run isn't available and synced
  // recordings stay `synced`.
  jobs::EngineFactory engine;
  asr::AsrOptions asr;
  // A language model; without one, planner.plan isn't available and
  // transcribed recordings stay `transcribed`.
  jobs::LlmFactory llm;
  // The planner's read-only lookups and where the user is (plan_job.hpp).
  // Without fetch, the lookups are the ones the app answers (lookups.hpp),
  // each waited for up to lookup_timeout.
  std::function<nlohmann::json(const planner::Item &)> fetch;
  std::chrono::milliseconds lookup_timeout = std::chrono::seconds(10);
  std::function<int(std::int64_t unix_ms)> utc_offset;
  // Unix ms; the system clock when empty.
  std::function<std::int64_t()> now;
  std::chrono::milliseconds link_timeout = std::chrono::seconds(5);
  // How long pairing waits for the puck's button.
  std::chrono::milliseconds pair_confirm_wait = std::chrono::seconds(60);
  // Where model files live; data_dir/models when empty.
  std::filesystem::path models_dir;
  // The models this context offers: the built-in manifest when empty.
  std::string manifest_json;
  // The device models are chosen for: this machine when unset.
  std::optional<models::Device> device;
  // Each event a malloc'd copy the callback frees (MN_EVENTS_OWNED).
  bool events_owned = false;
  // False for read-only users (micnote-cli db): the store opens, but queued
  // jobs stay queued instead of running (a leftover sync would open a port).
  bool run_jobs = true;
  // How Claude is reached (cloud_job.hpp), in builds with MICNOTE_CLOUD
  // (off by default); without it, items can be previewed for the cloud but
  // not sent. base_url and wait: for tests.
  std::shared_ptr<http::Client> http;
  std::string claude_base_url;
  std::function<bool(std::chrono::milliseconds)> claude_wait;
};

class Context {
 public:
  // Opens (or creates) data_dir/micnote.db with the db_key secret, and
  // starts the job queue.
  static std::expected<std::unique_ptr<Context>, ApiError> Open(const mn_config &config);
  static std::expected<std::unique_ptr<Context>, ApiError> Open(
      const std::filesystem::path &data_dir, std::unique_ptr<secrets::Secrets> secrets,
      mn_event_fn on_event, void *user_data, ContextOptions options = {});

  Context(const Context &) = delete;
  Context &operator=(const Context &) = delete;
  Context(Context &&) = delete;
  Context &operator=(Context &&) = delete;
  ~Context();

  struct Response {
    mn_status status = MN_OK;
    std::string json;
  };
  // One method call; never throws (a C++ exception becomes MN_E_INTERNAL).
  Response Call(std::string_view method, std::string_view params_json);

  struct Submitted {
    mn_status status = MN_OK;
    std::uint64_t job = 0;
    std::string error_json;  // set when status != MN_OK
  };
  // Queues a job: "sync.run@1" {usb}, "transcribe.run@1" or
  // "devices.pair@1" {usb, name?},
  // "planner.plan@1" {recording}, "planner.redraft@1" {action, instruction},
  // "planner.cloud_draft@1" {item, preview_hash}.
  Submitted Submit(std::string_view method, std::string_view params_json);
  // MN_OK, or MN_E_NOT_FOUND if the job isn't queued or running.
  mn_status Cancel(std::uint64_t job);
  // Wakes the queue's workers (tests that move the clock).
  void PokeJobs() { queue_->Poke(); }

  [[nodiscard]] const std::filesystem::path &data_dir() const { return data_dir_; }
  [[nodiscard]] const std::filesystem::path &models_dir() const { return options_.models_dir; }
  [[nodiscard]] const models::Registry &registry() const { return registry_; }
  [[nodiscard]] const models::Device &device() const { return device_; }
#if defined(MICNOTE_HAVE_CLOUD)
  [[nodiscard]] const jobs::CloudDeps &cloud_deps() const { return cloud_deps_; }
#endif
  [[nodiscard]] HostLookups &lookups() { return *lookups_; }
  [[nodiscard]] planner::LiveRegistry &schemas() { return schemas_; }
  [[nodiscard]] secrets::Secrets &secrets() { return *secrets_; }
  void Emit(const std::string &event_json) const;
  // Milliseconds since 1970, by the context's clock (tests set it).
  [[nodiscard]] std::int64_t Now() const { return options_.now(); }

 private:
  Context(std::filesystem::path data_dir, std::unique_ptr<secrets::Secrets> secrets, store::Db db,
          models::Registry registry, mn_event_fn on_event, void *user_data, ContextOptions options);
  std::expected<std::string, ApiError> Dispatch(std::string_view method,
                                                std::string_view params_json);

  std::filesystem::path data_dir_;
  std::unique_ptr<secrets::Secrets> secrets_;
  // One connection, one caller at a time. (The writer thread and reader
  // pool of §4.1 come with the job queue.)
  std::mutex db_mutex_;
  store::Db db_;
  models::Registry registry_;
  models::Device device_;  // options' device, or this machine
  mn_event_fn on_event_;
  void *user_data_;
  ContextOptions options_;
  jobs::SyncDeps sync_deps_;
  jobs::PairDeps pair_deps_;
  jobs::TranscribeDeps transcribe_deps_;
  // The built-in definitions always load (planner_schema_test.cpp).
  planner::LiveRegistry schemas_{
      planner::SchemaRegistry::Builtin().value_or(planner::SchemaRegistry())};
  jobs::PlanDeps plan_deps_;
#if defined(MICNOTE_HAVE_CLOUD)
  jobs::CloudDeps cloud_deps_;
#endif
  std::unique_ptr<HostLookups> lookups_;
  // Last: it stops (joining its workers) before the store goes away.
  std::unique_ptr<jobs::JobQueue> queue_;
};

// The JSON body of an error response.
std::string ErrorJson(const ApiError &e);

}  // namespace micnote::api
