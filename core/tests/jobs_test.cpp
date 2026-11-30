// The job queue (stage 2 §4.8), the sync job against the fake puck, and the
// transcribe job with a fake engine. Store failures are injected inside
// DbAccess, on the thread that runs the job.
#include <gtest/gtest.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <filesystem>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <random>
#include <span>
#include <string>
#include <thread>
#include <vector>

#if !defined(_WIN32)
#include <cstdlib>

#include <fcntl.h>
#include <unistd.h>
#endif

#include "api/context.hpp"
#include "asr/transcribe.hpp"
#include "fake_puck.hpp"
#if defined(MICNOTE_HAVE_CLOUD)
#include "jobs/cloud_job.hpp"
#endif
#include "jobs/pair_job.hpp"
#include "jobs/queue.hpp"
#include "jobs/sync_job.hpp"
#include "jobs/transcribe_job.hpp"
#include "secrets/secrets.hpp"
#include "store/db.hpp"
#include "store/repos.hpp"
#include "store/schema.hpp"
#include <nlohmann/json.hpp>

namespace {

namespace fs = std::filesystem;
namespace st = micnote::store;
namespace jobs = micnote::jobs;
using jobs::JobError;
using jobs::JobQueue;
using jobs::JobResult;
using micnote::test::Borrowed;
using micnote::test::FakePuck;
using nlohmann::json;
using ErrKind = JobError::Kind;

st::DbKey Key() {
  st::DbKey k{};
  k.fill(std::byte{0x5A});
  return k;
}

// A migrated store, the DbAccess the queue and jobs use (with optional
// fault injection on the calling thread), events, and a settable clock.
class Fixture : public ::testing::Test {
 public:
  Fixture() {
    std::random_device rd;
    dir_ = fs::temp_directory_path() / ("micnote-jobs-test-" + std::to_string(rd()));
    fs::create_directories(dir_);
    auto db = st::Db::Open(dir_ / "micnote.db", Key());
    EXPECT_TRUE(db);
    EXPECT_TRUE(st::Migrate(*db));
    db_ = std::make_unique<st::Db>(std::move(*db));
    access_ = [this](const std::function<void(st::Db &)> &fn) {
      const std::scoped_lock lock(db_mu_);
      if (fail_next_access_ > 0) {
        st::Db::FailAfter(fail_next_access_);
        fail_next_access_ = 0;
      }
      fn(*db_);
      st::Db::FailAfter(0);
    };
  }
  Fixture(const Fixture &) = delete;
  Fixture &operator=(const Fixture &) = delete;
  Fixture(Fixture &&) = delete;
  Fixture &operator=(Fixture &&) = delete;
  ~Fixture() override {
    db_.reset();
    std::error_code ec;
    fs::remove_all(dir_, ec);
  }

 protected:
  void Emit(const std::string &e) {
    const std::scoped_lock lock(ev_mu_);
    events_.push_back(json::parse(e));
    ev_cv_.notify_all();
  }
  std::function<void(const std::string &)> Emitter() {
    return [this](const std::string &e) { Emit(e); };
  }
  std::function<std::int64_t()> Clock() {
    return [this] { return now_.load(); };
  }
  // Waits for an event of `type` (for `job`, if given); fails the test after 10 s.
  json WaitFor(const std::string &type, std::int64_t job = -1) {
    std::unique_lock lock(ev_mu_);
    json found;
    const bool ok = ev_cv_.wait_for(lock, std::chrono::seconds(10), [&] {
      for (const auto &e : events_) {
        if (e["type"] == type && (job < 0 || e.value("job", std::int64_t{-2}) == job)) {
          found = e;
          return true;
        }
      }
      return false;
    });
    EXPECT_TRUE(ok) << "no " << type << " event";
    return found;
  }
  std::size_t Count(const std::string &type) {
    const std::scoped_lock lock(ev_mu_);
    return static_cast<std::size_t>(
        std::ranges::count_if(events_, [&](const json &e) { return e["type"] == type; }));
  }
  void ClearEvents() {
    const std::scoped_lock lock(ev_mu_);
    events_.clear();
  }
  st::Job Job(std::int64_t id) {
    st::Job j;
    access_([&](st::Db &db) { j = st::GetJob(db, id).value().value(); });
    return j;
  }
  // The `n`-th database call inside the next DbAccess fails.
  void FailNextAccess(int n) {
    const std::scoped_lock lock(db_mu_);
    fail_next_access_ = n;
  }

  [[nodiscard]] const fs::path &dir() const { return dir_; }
  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  jobs::DbAccess access_;
  std::atomic<std::int64_t> now_{1'000'000};
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)

 private:
  fs::path dir_;
  std::mutex db_mu_;
  std::unique_ptr<st::Db> db_;
  int fail_next_access_ = 0;
  std::mutex ev_mu_;
  std::condition_variable ev_cv_;
  std::vector<json> events_;
};

// ---- the queue ------------------------------------------------------------------

using QueueTest = Fixture;

TEST_F(QueueTest, RunsJobsAndReportsProgress) {
  JobQueue q(access_, Emitter(), Clock());
  std::atomic<int> ran{0};
  q.Register("work", [&](jobs::JobContext &ctx) -> JobResult {
    ctx.Progress(50);
    EXPECT_EQ(ctx.job().params_json, R"({"x":1})");
    EXPECT_EQ(ctx.Now(), 1'000'000);
    ++ran;
    return {};
  });
  EXPECT_TRUE(q.Handles("work"));
  EXPECT_FALSE(q.Handles("other"));
  ASSERT_TRUE(q.Start());
  const auto id = q.Submit("work", 7, R"({"x":1})").value();
  WaitFor("job.done", id);
  EXPECT_EQ(WaitFor("job.progress", id)["pct"], 50);
  EXPECT_EQ(ran, 1);
  const st::Job j = Job(id);
  EXPECT_EQ(j.state, st::JobState::kDone);
  EXPECT_EQ(j.attempts, 1);
  EXPECT_EQ(j.ref_id, 7);
}

TEST_F(QueueTest, RetriesWithBackoffThenGivesUp) {
  JobQueue q(access_, Emitter(), Clock());
  std::atomic<int> ran{0};
  q.Register("flaky", [&](jobs::JobContext &) -> JobResult {
    ++ran;
    return std::unexpected(JobError{.kind = ErrKind::kRetryable, .message = "puck away"});
  });
  ASSERT_TRUE(q.Start());
  const auto id = q.Submit("flaky", std::nullopt, "{}").value();
  for (int attempt = 1; attempt <= jobs::kMaxAttempts; ++attempt) {
    const json e = WaitFor("job.failed", id);
    const st::Job j = Job(id);
    EXPECT_EQ(j.attempts, attempt);
    EXPECT_EQ(j.last_error, "puck away");
    if (attempt < jobs::kMaxAttempts) {
      EXPECT_EQ(j.state, st::JobState::kQueued);
      EXPECT_EQ(e["retry_at"], jobs::RetryAt(now_, attempt));
      // Not before its time...
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
      EXPECT_EQ(ran, attempt);
      // ...but as soon as it's due.
      ClearEvents();
      now_ = j.not_before;
      q.Poke();
    } else {
      EXPECT_EQ(j.state, st::JobState::kDead);
      EXPECT_EQ(e["retry_at"], nullptr);
    }
  }
  EXPECT_EQ(jobs::RetryAt(0, 1), 2 * 60 * 1000);
  EXPECT_EQ(jobs::RetryAt(0, 3), 8 * 60 * 1000);
}

TEST_F(QueueTest, AFatalErrorIsFinal) {
  JobQueue q(access_, Emitter(), Clock());
  q.Register("bad", [](jobs::JobContext &) -> JobResult {
    return std::unexpected(JobError{.kind = ErrKind::kFatal, .message = "not paired"});
  });
  ASSERT_TRUE(q.Start());
  const auto id = q.Submit("bad", std::nullopt, "{}").value();
  EXPECT_EQ(WaitFor("job.failed", id)["error"], "not paired");
  EXPECT_EQ(Job(id).state, st::JobState::kDead);
}

TEST_F(QueueTest, CancelQueuedAndRunning) {
  JobQueue q(access_, Emitter(), Clock());
  std::atomic<bool> started{false};
  q.Register("long", [&](jobs::JobContext &ctx) -> JobResult {
    started = true;
    while (!ctx.Cancelled()) {
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return std::unexpected(JobError{.kind = ErrKind::kStopped, .message = "stopped"});
  });
  // Queued (the queue isn't running yet): cancelled in the store.
  const auto queued = q.Submit("long", std::nullopt, "{}").value();
  EXPECT_TRUE(q.Cancel(queued));
  EXPECT_EQ(Job(queued).state, st::JobState::kCancelled);
  EXPECT_FALSE(q.Cancel(queued));
  EXPECT_FALSE(q.Cancel(12345));

  ASSERT_TRUE(q.Start());
  const auto running = q.Submit("long", std::nullopt, "{}").value();
  while (!started) {
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  EXPECT_TRUE(q.Cancel(running));
  WaitFor("job.cancelled", running);
  EXPECT_EQ(Job(running).state, st::JobState::kCancelled);
}

TEST_F(QueueTest, StoppingPausesARunningJobForNextTime) {
  std::atomic<bool> started{false};
  const auto hold = [&](jobs::JobContext &ctx) -> JobResult {
    started = true;
    while (!ctx.Cancelled()) {
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return std::unexpected(JobError{.kind = ErrKind::kStopped, .message = "stopped"});
  };
  std::int64_t id = 0;
  {
    JobQueue q(access_, Emitter(), Clock());
    q.Register("long", hold);
    ASSERT_TRUE(q.Start());
    id = q.Submit("long", std::nullopt, "{}").value();
    while (!started) {
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
  }  // stopped
  EXPECT_EQ(WaitFor("job.paused", id)["kind"], "long");
  st::Job j = Job(id);
  EXPECT_EQ(j.state, st::JobState::kQueued);
  EXPECT_EQ(j.attempts, 0) << "a paused attempt doesn't count";

  // The next queue picks it up.
  JobQueue again(access_, Emitter(), Clock());
  again.Register("long", [](jobs::JobContext &) -> JobResult { return {}; });
  ASSERT_TRUE(again.Start());
  WaitFor("job.done", id);
}

TEST_F(QueueTest, APausedKindStartsNothingUntilResumed) {
  JobQueue q(access_, Emitter(), Clock());
  std::atomic<int> ran{0};
  q.Register("transcribe", [&](jobs::JobContext &) -> JobResult {
    ++ran;
    return {};
  });
  q.SetPaused("transcribe", true);
  ASSERT_TRUE(q.Start());
  const auto id = q.Submit("transcribe", 1, "{}").value();
  q.Poke();  // a poke alone doesn't unpause
  std::this_thread::sleep_for(std::chrono::milliseconds(50));
  EXPECT_EQ(ran, 0);
  EXPECT_EQ(Job(id).state, st::JobState::kQueued);
  q.SetPaused("transcribe", false);
  WaitFor("job.done", id);
  EXPECT_EQ(ran, 1);
  // Stopping while the worker waits paused.
  q.SetPaused("transcribe", true);
  std::this_thread::sleep_for(std::chrono::milliseconds(50));
  q.Stop();
}

TEST_F(QueueTest, ACrashedRunIsRequeuedAtStart) {
  std::int64_t id = 0;
  access_([&](st::Db &d) {
    id = st::EnqueueJob(d, "work", std::nullopt, "{}", 1).value();
    ASSERT_TRUE(st::ClaimJob(d, "work", 1).value().has_value());  // now `running`
  });
  JobQueue q(access_, Emitter(), Clock());
  q.Register("work", [](jobs::JobContext &) -> JobResult { return {}; });
  ASSERT_TRUE(q.Start());
  WaitFor("job.done", id);
}

TEST_F(QueueTest, StoreErrors) {
  JobQueue q(access_, Emitter(), Clock());
  q.Register("work", [](jobs::JobContext &) -> JobResult { return {}; });

  // Start's requeue failing is reported (and the workers run anyway).
  FailNextAccess(1);
  EXPECT_FALSE(q.Start());
  // Submit failing.
  FailNextAccess(1);
  EXPECT_FALSE(q.Submit("work", std::nullopt, "{}"));
  // Cancel failing: reported as "not cancelled".
  FailNextAccess(1);
  EXPECT_FALSE(q.Cancel(1));

  // A claim failing: the worker backs off and tries again.
  const auto id = q.Submit("work", std::nullopt, "{}");
  ASSERT_TRUE(id);
  WaitFor("job.done", *id);

  // Settling failing: reported; the job stays running for the next Start.
  ClearEvents();
  std::int64_t id2 = 0;
  {
    JobQueue q2(access_, Emitter(), Clock());
    q2.Register("slow", [&](jobs::JobContext &) -> JobResult {
      FailNextAccess(1);  // the settle that follows
      return {};
    });
    ASSERT_TRUE(q2.Start());
    id2 = q2.Submit("slow", std::nullopt, "{}").value();
    WaitFor("job.store_error", id2);
  }
  EXPECT_EQ(Job(id2).state, st::JobState::kRunning);
}

TEST_F(QueueTest, AClaimThatFailsIsRetried) {
  JobQueue q(access_, Emitter(), Clock());
  q.Register("work", [](jobs::JobContext &) -> JobResult { return {}; });
  std::int64_t id = 0;
  access_([&](st::Db &d) { id = st::EnqueueJob(d, "work", std::nullopt, "{}", 1).value(); });
  FailNextAccess(1);  // Start's requeue: reported
  EXPECT_FALSE(q.Start());
  FailNextAccess(1);  // the first claim
  q.Poke();
  WaitFor("job.done", id);
}

// ---- the sync job -------------------------------------------------------------------

constexpr micnote::crypto::LinkKey kLink = [] {
  micnote::crypto::LinkKey k{};
  for (std::size_t i = 0; i < k.size(); ++i) {
    k.at(i) = static_cast<std::byte>(0x40 + i);
  }
  return k;
}();

class SyncTest : public Fixture {
 public:
  SyncTest() : secrets_(dir() / "secrets") {
    micnote::test::LoadVectors(puck_);
    puck_.strict = true;
    const auto host = micnote::test::KeyNamed("host_a");
    std::array<std::byte, 8> id{};
    std::ranges::copy(host.host_id(), id.begin());
    puck_.hosts[id] = {.link_key = kLink, .name = "host_a"};
    StoreHostKey("host_a");
    EXPECT_TRUE(secrets_.Set(micnote::secrets::LinkKeyName("0102030405060708"), kLink));
    deps_ =
        jobs::SyncDeps{.data_dir = dir() / "data",
                       .secrets = &secrets_,
                       .open = [this](const std::string &port)
                           -> std::expected<std::unique_ptr<micnote::transport::Transport>,
                                            micnote::transport::TransportError> {
                         if (port != "fake") {
                           return std::unexpected(micnote::transport::TransportError::kIo);
                         }
                         puck_.Reconnect();
                         return std::make_unique<Borrowed>(puck_);
                       },
                       .timeout = std::chrono::milliseconds(20),
                       .on_recording = [this](std::int64_t r) { new_recordings_.push_back(r); }};
  }

 protected:
  void StoreHostKey(const std::string &name) {
    const std::string hex = micnote::test::Vectors()["keys"][name]["priv"].get<std::string>();
    std::vector<std::byte> priv;
    for (std::size_t i = 0; i < hex.size(); i += 2) {
      priv.push_back(static_cast<std::byte>(std::stoul(hex.substr(i, 2), nullptr, 16)));
    }
    EXPECT_TRUE(secrets_.Set(micnote::secrets::kHostKey, priv));
  }

  JobResult Run(const std::string &params = R"({"usb":"fake"})", bool cancelled = false) {
    st::Job job;
    job.id = 1;
    job.kind = "sync";
    job.params_json = params;
    const std::atomic<bool> flag{cancelled};
    jobs::JobContext ctx(job, access_, Emitter(), flag, Clock());
    return jobs::RunSync(ctx, deps_);
  }

  std::vector<st::StoredRecording> Stored() {
    std::vector<st::StoredRecording> out;
    access_([&](st::Db &d) { out = st::ListRecordings(d).value(); });
    return out;
  }

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  FakePuck puck_;
  micnote::secrets::FileSecrets secrets_;
  jobs::SyncDeps deps_;
  std::vector<std::int64_t> new_recordings_;
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(SyncTest, StoresAcksAndChains) {
  ASSERT_TRUE(Run()) << Run().error().message;
  const auto stored = Stored();
  // The fallback-key recording isn't for this host: left on the puck.
  ASSERT_EQ(stored.size(), 2U);
  EXPECT_EQ(puck_.recordings.size(), 1U);
  EXPECT_EQ(new_recordings_.size(), 2U);
  EXPECT_EQ(Count("recording.new"), 2U);
  for (const auto &r : stored) {
    EXPECT_TRUE(fs::exists(deps_.data_dir / r.mnr_path)) << r.mnr_path;
    EXPECT_EQ(r.sha256.size(), 32U);
    EXPECT_EQ(r.state, st::RecordingState::kSynced);
    EXPECT_EQ(r.time_confidence, st::TimeConfidence::kRtc);
  }
  EXPECT_EQ(puck_.last_set_time, 1'000'000U);
  // The device and a clock observation.
  std::vector<st::Device> devices;
  access_([&](st::Db &d) { devices = st::ListDevices(d).value(); });
  ASSERT_EQ(devices.size(), 1U);
  EXPECT_EQ(devices[0].last_seen, 1'000'000);
  EXPECT_EQ(devices[0].fw_version, "0.0.0");
  std::vector<st::ClockObservation> obs;
  access_([&](st::Db &d) { obs = st::ClockObservations(d, devices[0].id, 0).value(); });
  EXPECT_EQ(obs.size(), 1U);

  // Again: nothing new, no duplicates.
  ASSERT_TRUE(Run());
  EXPECT_EQ(Stored().size(), 2U);
  EXPECT_EQ(new_recordings_.size(), 2U);
}

TEST_F(SyncTest, AStoredButUnackedRecordingIsAckedNotStoredAgain) {
  ASSERT_TRUE(Run());
  micnote::test::LoadVectors(puck_);  // as if the acks were lost
  ASSERT_EQ(puck_.recordings.size(), 3U);
  ASSERT_TRUE(Run());
  EXPECT_EQ(Stored().size(), 2U);
  EXPECT_EQ(puck_.recordings.size(), 1U);
  EXPECT_EQ(new_recordings_.size(), 2U);
}

// A recording of the fake puck's boot 0 with no time, stored earlier.
std::int64_t SeedUndated(st::Db &d) {
  st::Device dev;
  dev.device_id = {std::byte{1}, std::byte{2}, std::byte{3}, std::byte{4},
                   std::byte{5}, std::byte{6}, std::byte{7}, std::byte{8}};
  dev.paired_at = 1;
  const auto device = st::UpsertDevice(d, dev).value();
  st::StoredRecording r;
  r.device = device;
  r.rec_id = 99;
  r.start_boot = 0;
  r.start_uptime_ms = 0;
  r.mnr_path = "x.mnr";
  r.created_at = 1;
  return st::InsertRecording(d, r).value();
}

TEST_F(SyncTest, RepairsUndatedRecordingsOfTheSameBoot) {
  std::int64_t rec = 0;
  access_([&](st::Db &d) { rec = SeedUndated(d); });
  ASSERT_TRUE(Run());
  st::StoredRecording r;
  access_([&](st::Db &d) { r = st::GetRecording(d, rec).value().value(); });
  EXPECT_EQ(r.time_confidence, st::TimeConfidence::kRepaired);
  EXPECT_EQ(r.start_unix_ms_fixed, 1'000'000);
}

TEST_F(SyncTest, SkipsARecordingStillInProgress) {
  puck_.incomplete_id = 0x0000000100000001ULL;
  ASSERT_TRUE(Run());
  EXPECT_EQ(Stored().size(), 1U);
}

TEST_F(SyncTest, Failures) {
  const auto kind = [&](const std::string &params = R"({"usb":"fake"})") {
    const auto r = Run(params);
    EXPECT_FALSE(r);
    return r ? ErrKind::kStopped : r.error().kind;
  };
  EXPECT_EQ(kind("{}"), ErrKind::kFatal);
  EXPECT_EQ(kind("[1]"), ErrKind::kFatal);
  EXPECT_EQ(kind(R"({"usb":1})"), ErrKind::kFatal);
  EXPECT_EQ(kind(R"({"usb":"nope"})"), ErrKind::kRetryable);
  for (const auto tag :
       {micnote_v1_Frame_hello_tag, micnote_v1_Frame_auth_tag, micnote_v1_Frame_set_time_tag,
        micnote_v1_Frame_get_status_tag, micnote_v1_Frame_list_recordings_tag,
        micnote_v1_Frame_fetch_tag, micnote_v1_Frame_ack_tag}) {
    puck_.error_on = tag;  // Error{BUSY}: try again later
    EXPECT_EQ(kind(), ErrKind::kRetryable) << tag;
  }
  puck_.error_on.reset();

  // The puck goes quiet: a timeout, worth trying again.
  puck_.override_next = [](const micnote_v1_Frame &) { return std::vector<micnote_v1_Frame>{}; };
  EXPECT_EQ(kind(), ErrKind::kRetryable);

  // Cancelled before the first recording.
  EXPECT_EQ(Run(R"({"usb":"fake"})", true).error().kind, ErrKind::kStopped);
}

TEST_F(SyncTest, AckOfAStoredRecordingFails) {
  ASSERT_TRUE(Run());
  micnote::test::LoadVectors(puck_);
  puck_.error_on = micnote_v1_Frame_ack_tag;
  EXPECT_EQ(Run().error().kind, ErrKind::kRetryable);
}

TEST_F(SyncTest, PairingProblemsAreFinal) {
  // No link key for this puck.
  EXPECT_TRUE(
      secrets_.Set(micnote::secrets::LinkKeyName("0102030405060708"), std::vector<std::byte>(3)));
  EXPECT_EQ(Run().error().kind, ErrKind::kFatal);
  // Another link key: the puck's proof doesn't verify.
  auto other = kLink;
  other[0] ^= std::byte{1};
  EXPECT_TRUE(secrets_.Set(micnote::secrets::LinkKeyName("0102030405060708"), other));
  const auto wrong = Run();
  EXPECT_EQ(wrong.error().kind, ErrKind::kFatal);
  EXPECT_NE(wrong.error().message.find("didn't prove"), std::string::npos);
  // A host the puck doesn't know: UNPAIRED.
  StoreHostKey("host_b");
  EXPECT_EQ(Run().error().kind, ErrKind::kFatal);
  // No host key at all.
  EXPECT_TRUE(secrets_.Set(micnote::secrets::kHostKey, std::vector<std::byte>(5)));
  EXPECT_EQ(Run().error().kind, ErrKind::kFatal);
}

TEST_F(SyncTest, CantWriteTheFile) {
  fs::create_directories(deps_.data_dir);
  std::ofstream(deps_.data_dir / "rec") << "a file where the directory goes";
  EXPECT_EQ(Run().error().kind, ErrKind::kRetryable);
  EXPECT_EQ(Stored().size(), 0U);
}

TEST_F(SyncTest, CantRenameIntoPlace) {
  // Where each file goes, from a first sync...
  ASSERT_TRUE(Run());
  const auto stored = Stored();
  access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("DELETE FROM recordings")); });
  // ...is now a directory that isn't empty.
  for (const auto &r : stored) {
    const fs::path p = deps_.data_dir / r.mnr_path;
    fs::remove(p);
    fs::create_directories(p / "in-the-way");
  }
  micnote::test::LoadVectors(puck_);
  EXPECT_EQ(Run().error().kind, ErrKind::kRetryable);
  EXPECT_EQ(Stored().size(), 0U);
}

TEST_F(SyncTest, StoreFailuresAreRetryable) {
  // Fail the n-th database call of each access in turn, until a run gets
  // through: every store step reports a retryable error.
  for (int access = 0; access < 8; ++access) {
    for (int n = 1; n < 12; ++n) {
      std::atomic<int> seen{0};
      const jobs::DbAccess inner = access_;
      deps_.on_recording = {};
      const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
        if (seen++ == access) {
          FailNextAccess(n);
        }
        inner(fn);
      };
      st::Job job;
      job.id = 1;
      job.kind = "sync";
      job.params_json = R"({"usb":"fake"})";
      const std::atomic<bool> flag{false};
      jobs::JobContext ctx(job, failing, Emitter(), flag, Clock());
      // Every step runs each time: nothing stored yet, and one recording
      // waiting for a time.
      access_([&](st::Db &d) {
        ASSERT_TRUE(d.Exec("DELETE FROM recordings"));
        SeedUndated(d);
      });
      micnote::test::LoadVectors(puck_);
      const auto r = jobs::RunSync(ctx, deps_);
      if (!r) {
        EXPECT_EQ(r.error().kind, ErrKind::kRetryable) << access << "/" << n;
      }
    }
  }
}

// ---- the transcribe job ------------------------------------------------------------

class FakeEngine final : public micnote::asr::AsrEngine {
 public:
  std::expected<std::vector<micnote::asr::AsrSegment>, micnote::asr::AsrError> Run(
      std::span<const float> pcm, const micnote::asr::AsrOptions & /*options*/) override {
    if (fail) {
      return std::unexpected(micnote::asr::AsrError::kFailed);
    }
    return std::vector<micnote::asr::AsrSegment>{
        {.start_ms = 0,
         .end_ms = static_cast<std::int64_t>(pcm.size() / 16),
         .text = "email Jeff about the budget",
         .avg_logprob = -0.2,
         .no_speech_prob = 0.1}};
  }
  [[nodiscard]] std::string Model() const override { return "fake-model"; }
  [[nodiscard]] std::string Backend() const override { return "test"; }
  bool fail = false;
};

class TranscribeTest : public SyncTest {
 public:
  TranscribeTest() {
    EXPECT_TRUE(SyncTest::Run());
    rec_ = Stored().at(0).id;
    tdeps_ = jobs::TranscribeDeps{
        .data_dir = deps_.data_dir,
        .secrets = &secrets_,
        .engine = [this]
        -> std::expected<std::shared_ptr<micnote::asr::AsrEngine>, micnote::asr::AsrError> {
          if (no_engine_) {
            return std::unexpected(micnote::asr::AsrError::kModel);
          }
          return engine_;
        },
        .options = {},
        .on_transcript = {}};
  }

 protected:
  JobResult Transcribe(std::optional<std::int64_t> ref, bool cancelled = false) {
    st::Job job;
    job.id = 2;
    job.kind = "transcribe";
    job.ref_id = ref;
    const std::atomic<bool> flag{cancelled};
    jobs::JobContext ctx(job, access_, Emitter(), flag, Clock());
    return jobs::RunTranscribe(ctx, tdeps_);
  }
  st::RecordingState State() {
    st::RecordingState s{};
    access_([&](st::Db &d) { s = st::GetRecording(d, rec_).value().value().state; });
    return s;
  }

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  std::int64_t rec_ = 0;
  std::shared_ptr<FakeEngine> engine_ = std::make_shared<FakeEngine>();
  bool no_engine_ = false;
  jobs::TranscribeDeps tdeps_;
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(TranscribeTest, StoresTheTranscript) {
  ASSERT_TRUE(Transcribe(rec_));
  EXPECT_EQ(State(), st::RecordingState::kTranscribed);
  st::Transcript t;
  access_([&](st::Db &d) { t = st::GetTranscript(d, rec_).value().value(); });
  EXPECT_EQ(t.model, "fake-model");
  EXPECT_EQ(t.backend, "test");
  ASSERT_EQ(t.segments.size(), 1U);
  EXPECT_EQ(t.segments[0].text, "email Jeff about the budget");
  EXPECT_GT(t.segments[0].end_ms, 1000);
  EXPECT_EQ(WaitFor("transcript.ready")["recording"], rec_);
  EXPECT_GE(Count("job.progress"), 1U);
}

TEST_F(TranscribeTest, Failures) {
  EXPECT_EQ(Transcribe(std::nullopt).error().kind, ErrKind::kFatal);
  EXPECT_EQ(Transcribe(424242).error().kind, ErrKind::kFatal);

  // No engine yet (the model isn't downloaded): retry later, recording fine.
  no_engine_ = true;
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kRetryable);
  EXPECT_EQ(State(), st::RecordingState::kSynced);
  no_engine_ = false;

  // Cancelled: back to synced.
  EXPECT_EQ(Transcribe(rec_, true).error().kind, ErrKind::kStopped);
  EXPECT_EQ(State(), st::RecordingState::kSynced);

  // The engine fails: the recording is marked.
  engine_->fail = true;
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kFatal);
  EXPECT_EQ(State(), st::RecordingState::kError);
  engine_->fail = false;
}

TEST_F(TranscribeTest, FileAndKeyProblems) {
  st::StoredRecording r;
  access_([&](st::Db &d) { r = st::GetRecording(d, rec_).value().value(); });
  // Another host's key can't decrypt it.
  StoreHostKey("host_b");
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kFatal);
  EXPECT_EQ(State(), st::RecordingState::kError);
  StoreHostKey("host_a");
  // A host key that isn't one, and none at all.
  EXPECT_TRUE(secrets_.Set(micnote::secrets::kHostKey, std::vector<std::byte>(1)));
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kFatal);
  fs::remove(dir() / "secrets" / micnote::secrets::kHostKey);
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kFatal);
  StoreHostKey("host_a");
  // The file is gone.
  fs::remove(deps_.data_dir / r.mnr_path);
  EXPECT_EQ(Transcribe(rec_).error().kind, ErrKind::kFatal);
}

TEST_F(TranscribeTest, StoreFailuresAreRetryable) {
  for (int access = 0; access < 2; ++access) {
    // The first access (load) and the last (save); the save is the 3rd.
    const int which = access == 0 ? 0 : 1;
    for (int n = 1; n < 10; ++n) {
      std::atomic<int> seen{0};
      const jobs::DbAccess inner = access_;
      const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
        if (seen++ == (which == 0 ? 0 : 1)) {
          FailNextAccess(n);
        }
        inner(fn);
      };
      st::Job job;
      job.id = 3;
      job.kind = "transcribe";
      job.ref_id = rec_;
      const std::atomic<bool> flag{false};
      jobs::JobContext ctx(job, failing, Emitter(), flag, Clock());
      const auto r = jobs::RunTranscribe(ctx, tdeps_);
      if (!r) {
        EXPECT_EQ(r.error().kind, ErrKind::kRetryable) << access << "/" << n;
      }
    }
  }
}

// ---- the pairing job ---------------------------------------------------------------

// A host that has never paired: no host key, and the puck doesn't know it.
class PairJobTest : public SyncTest {
 public:
  PairJobTest() {
    EXPECT_TRUE(secrets_.Remove(micnote::secrets::kHostKey));
    EXPECT_TRUE(secrets_.Remove(micnote::secrets::LinkKeyName("0102030405060708")));
    puck_.pairing = true;
    pdeps_ = jobs::PairDeps{.secrets = &secrets_,
                            .open = deps_.open,
                            .timeout = std::chrono::milliseconds(20),
                            .confirm_wait = std::chrono::milliseconds(200)};
  }

 protected:
  JobResult Pair(const std::string &params = R"({"usb":"fake","name":"laptop"})") {
    st::Job job;
    job.id = 9;
    job.kind = "pair";
    job.params_json = params;
    const std::atomic<bool> flag{false};
    jobs::JobContext ctx(job, access_, Emitter(), flag, Clock());
    return jobs::RunPair(ctx, pdeps_);
  }

  // NOLINTNEXTLINE(cppcoreguidelines-non-private-member-variables-in-classes): fixture state
  jobs::PairDeps pdeps_;
};

TEST_F(PairJobTest, PairsAFreshHost) {
  const std::size_t hosts_before = puck_.hosts.size();
  ASSERT_TRUE(Pair()) << Pair().error().message;
  // The host key was made, and the puck now knows this host by name.
  const auto host = secrets_.Get(micnote::secrets::kHostKey);
  ASSERT_TRUE(host);
  EXPECT_EQ(host->size(), 32U);
  ASSERT_EQ(puck_.hosts.size(), hosts_before + 1);
  bool named = false;
  for (const auto &[id, h] : puck_.hosts) {
    named = named || h.name == "laptop";
  }
  EXPECT_TRUE(named);
  // The colours were shown, then the puck recorded.
  const json sas = WaitFor("pairing.sas");
  EXPECT_EQ(sas["job"], 9);
  EXPECT_EQ(sas["device_id"], "0102030405060708");
  EXPECT_EQ(sas["colours"].size(), 4U);
  const json paired = WaitFor("device.paired");
  EXPECT_EQ(paired["device_id"], "0102030405060708");
  access_([&](st::Db &d) {
    const auto devices = st::ListDevices(d).value();
    ASSERT_EQ(devices.size(), 1U);
    EXPECT_EQ(devices[0].name, "Puck 0708");
    EXPECT_TRUE(devices[0].host_slot.has_value());
    EXPECT_EQ(devices[0].fw_version, "0.1.0");
  });
  // The link key is the puck's: a sync with it works.
  ASSERT_TRUE(Run()) << Run().error().message;
  // Paired again (a new window): the same host key, and the name it has kept.
  access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("UPDATE devices SET name = 'Desk puck'")); });
  ASSERT_TRUE(Pair(R"({"usb":"fake"})"));
  EXPECT_EQ(secrets_.Get(micnote::secrets::kHostKey).value(), host.value());
  access_([&](st::Db &d) { EXPECT_EQ(st::ListDevices(d)->at(0).name, "Desk puck"); });
}

TEST_F(PairJobTest, Refusals) {
  for (const char *bad : {"nonsense", "{}", R"({"usb":3})"}) {
    EXPECT_TRUE(Pair(bad).error().message.contains("needs")) << bad;
  }
  EXPECT_TRUE(Pair(R"({"usb":"nowhere"})").error().message.contains("plugged in"));
  puck_.pairing = false;
  EXPECT_TRUE(Pair().error().message.contains("pairing mode"));
  puck_.pairing = true;
  puck_.low_order_device_key = true;
  EXPECT_TRUE(Pair().error().message.contains("invalid key"));
  EXPECT_TRUE(puck_.pair_cancelled) << "and the puck was told";
  puck_.error_on = micnote_v1_Frame_pair_confirm_tag;  // and when it can't be told
  EXPECT_TRUE(Pair().error().message.contains("drop the pairing itself"));
  puck_.error_on.reset();
  puck_.low_order_device_key = false;
  puck_.press_button = false;
  EXPECT_TRUE(Pair().error().message.contains("press its button"));
  puck_.press_button = true;
  puck_.fail_sends = true;
  EXPECT_TRUE(Pair().error().message.contains("Hello failed"));
  puck_.fail_sends = false;
  // Known to the puck, but its window is closed: refused at PairBegin.
  ASSERT_TRUE(Pair());
  puck_.pairing = false;
  EXPECT_TRUE(Pair().error().message.contains("pairing mode"));
  puck_.pairing = true;
  // A puck with four hosts already.
  for (std::uint8_t i = 0; i < 4; ++i) {
    puck_.hosts[std::array<std::byte, 8>{std::byte{0xEE}, std::byte{i}}] = {};
  }
  ASSERT_TRUE(secrets_.Remove(micnote::secrets::kHostKey));  // a new host, again
  EXPECT_TRUE(Pair().error().message.contains("PairBegin failed (device error"));
  // A host key of the wrong size can't be used.
  ASSERT_TRUE(secrets_.Set(micnote::secrets::kHostKey, std::vector<std::byte>(5)));
  EXPECT_TRUE(Pair().error().message.contains("host's key"));
}

TEST_F(PairJobTest, WhenTheKeyOrThePuckCantBeKept) {
  // A store that won't keep the link key.
  struct NoLinks final : micnote::secrets::Secrets {
    explicit NoLinks(micnote::secrets::Secrets &inner) : inner_(inner) {}
    std::expected<std::vector<std::byte>, micnote::secrets::SecretError> Get(
        std::string_view name) override {
      return inner_.Get(name);
    }
    std::expected<void, micnote::secrets::SecretError> Set(
        std::string_view name, std::span<const std::byte> value) override {
      if (name.starts_with("pucks/")) {
        return std::unexpected(micnote::secrets::SecretError::kIo);
      }
      return inner_.Set(name, value);
    }
    micnote::secrets::Secrets &inner_;
  } no_links(secrets_);
  pdeps_.secrets = &no_links;
  EXPECT_TRUE(Pair().error().message.contains("link key couldn't be stored"));
  pdeps_.secrets = &secrets_;
  // The store failing once it's paired.
  bool failed = false;
  for (int n = 1; n < 6 && !failed; ++n) {
    int seen = 0;
    const jobs::DbAccess inner = access_;
    const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
      if (seen++ == 0) {
        FailNextAccess(n);
      }
      inner(fn);
    };
    st::Job job;
    job.id = 9;
    job.kind = "pair";
    job.params_json = R"({"usb":"fake"})";
    const std::atomic<bool> flag{false};
    jobs::JobContext ctx(job, failing, Emitter(), flag, Clock());
    const auto r = jobs::RunPair(ctx, pdeps_);
    failed = !r && r.error().message.contains("couldn't be saved");
  }
  EXPECT_TRUE(failed);
}

// ---- the plan job ------------------------------------------------------------------

class FakeLlm final : public micnote::planner::Llm {
 public:
  std::expected<std::string, micnote::planner::LlmError> Complete(
      const micnote::planner::LlmRequest &request,
      const std::function<bool()> &keep_going) override {
    if (keep_going && !keep_going()) {
      return std::unexpected(micnote::planner::LlmError::kCancelled);
    }
    asked.push_back(request);
    const bool segmenting = request.user.starts_with("<transcript>");
    if (segmenting && before_draft) {
      const auto f = std::exchange(before_draft, {});
      f();
    }
    if (!segmenting && while_drafting) {
      const auto f = std::exchange(while_drafting, {});
      f();
    }
    return segmenting ? items : draft;
  }
  [[nodiscard]] std::string Model() const override { return "fake"; }
  [[nodiscard]] std::string Backend() const override { return "test"; }

  std::expected<std::string, micnote::planner::LlmError> items =
      R"({"items":[{"first":1,"last":1,"kind":"todo","intent":"email.send_email","text":"t"},
                   {"first":1,"last":1,"kind":"note","intent":"none","text":"n"}]})";
  std::expected<std::string, micnote::planner::LlmError> draft =
      R"({"params":{"to":["jeff@example.com"],"subject":"S","body_markdown":"B"}})";
  std::function<void()> before_draft;
  std::function<void()> while_drafting;
  std::vector<micnote::planner::LlmRequest> asked;
};

class PlanTest : public TranscribeTest {
 public:
  PlanTest() {
    EXPECT_TRUE(Transcribe(rec_));
    ClearEvents();
    pdeps_.llm = [this] {
      using Made =
          std::expected<std::shared_ptr<micnote::planner::Llm>, micnote::planner::LlmError>;
      return no_llm_ ? Made(std::unexpected(micnote::planner::LlmError::kModel)) : Made(llm_);
    };
    pdeps_.registry = &schemas_;
    pdeps_.fetch = [](const micnote::planner::Item &) {
      return json{{"contacts", {{{"name", "Jeff"}, {"emails", {"jeff@example.com"}}}}}};
    };
  }

 protected:
  JobResult Plan(std::optional<std::int64_t> ref) {
    st::Job job;
    job.id = 4;
    job.kind = "plan";
    job.ref_id = ref;
    jobs::JobContext ctx(job, access_, Emitter(), cancelled_, Clock());
    return jobs::RunPlan(ctx, pdeps_);
  }
  std::vector<st::StoredAction> Actions() {
    std::vector<st::StoredAction> out;
    access_([&](st::Db &d) { out = st::ListActions(d, rec_).value(); });
    return out;
  }

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  std::shared_ptr<FakeLlm> llm_ = std::make_shared<FakeLlm>();
  bool no_llm_ = false;
  std::atomic<bool> cancelled_{false};
  micnote::planner::LiveRegistry schemas_{micnote::planner::SchemaRegistry::Builtin().value()};
  jobs::PlanDeps pdeps_;
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(PlanTest, StoresItemsAndDrafts) {
  ASSERT_TRUE(Plan(rec_));
  EXPECT_EQ(State(), st::RecordingState::kPlanned);
  const auto actions = Actions();
  ASSERT_EQ(actions.size(), 1U);
  EXPECT_EQ(json::parse(actions[0].payload_json)["params"]["to"][0], "jeff@example.com");
  access_([&](st::Db &d) { EXPECT_EQ(st::ListItems(d, rec_)->size(), 2U); });
  EXPECT_EQ(WaitFor("items.ready")["recording"], rec_);
  EXPECT_GE(Count("job.progress"), 2U);
}

// Dates mean what they meant where and when the memo was recorded.
TEST_F(PlanTest, TodayIsWhenItWasRecorded) {
  const auto with = [&](std::optional<std::int64_t> start, int offset) {
    access_([&](st::Db &d) {
      ASSERT_TRUE(d.Exec("UPDATE recordings SET start_unix_ms = 0"));
      ASSERT_TRUE(st::SetRecordingTime(d, rec_, start, st::TimeConfidence::kRepaired));
    });
    pdeps_.utc_offset = [offset](std::int64_t) { return offset; };
    llm_->asked.clear();
    EXPECT_TRUE(Plan(rec_));
    return llm_->asked.at(0).system;
  };
  // 2025-11-22T03:06:40Z is still the 21st in New York.
  const std::string there = with(1763780800000, -300);
  EXPECT_TRUE(there.contains("today is Friday 2025-11-21")) << there;
  EXPECT_TRUE(there.contains("-05:00"));
  EXPECT_TRUE(with(1763780800000, 570).contains("+09:30"));
  now_ = 1763780800000;
  EXPECT_TRUE(with(std::nullopt, 0).contains("today is Saturday 2025-11-22")) << "else, now";
}

TEST_F(PlanTest, DraftsThatFailLeaveANote) {
  pdeps_.fetch = {};
  pdeps_.utc_offset = {};
  for (const char *bad : {"nonsense", R"({"params":{"to":["jeff@example.com"],"subject":1}})"}) {
    llm_->draft = bad;
    ASSERT_TRUE(Plan(rec_));
    EXPECT_TRUE(Actions().empty()) << bad;
    access_([&](st::Db &d) { EXPECT_EQ(st::ListItems(d, rec_)->size(), 2U); });
  }
  llm_->items = R"({"items":[]})";
  ASSERT_TRUE(Plan(rec_));
  EXPECT_EQ(State(), st::RecordingState::kPlanned);
}

// A connector registered while the library runs is one the planner can use.
TEST_F(PlanTest, RegisteredConnectors) {
  ASSERT_TRUE(schemas_.Add(R"({"connector":"notes","version":1,"actions":[{"type":"save_note",
      "description":"Save a note.","risk":"low","context_fetchers":[],
      "params_schema":{"type":"object","additionalProperties":false,"required":["text"],
      "properties":{"text":{"type":"string"}}}}]})"));
  llm_->items =
      R"({"items":[{"first":1,"last":1,"kind":"note","intent":"notes.save_note","text":"t"}]})";
  llm_->draft = R"({"params":{"text":"the budget"}})";
  ASSERT_TRUE(Plan(rec_));
  EXPECT_TRUE(llm_->asked.at(0).system.contains("notes.save_note")) << "offered to the model";
  ASSERT_EQ(Actions().size(), 1U);
  EXPECT_EQ(Actions()[0].connector, "notes");
}

// A review's comments must be on lines of the pull request's diff.
TEST_F(PlanTest, ReviewCommentsAreCheckedAgainstTheDiff) {
  llm_->items =
      R"({"items":[{"first":1,"last":1,"kind":"todo","intent":"github.review_pr","text":"t"}]})";
  pdeps_.fetch = [](const micnote::planner::Item &) {
    return json{{"pr",
                 {{"number", 7},
                  {"files", {{{"path", "src/a.cpp"}, {"patch", "@@ -1,2 +1,3 @@\n a\n+b\n c"}}}}}}};
  };
  const auto with = [&](int line) {
    llm_->draft = R"({"params":{"verdict":"COMMENT","summary_markdown":"ok","comments":[)"
                  R"({"path":"src/a.cpp","line":)" +
                  std::to_string(line) + R"(,"side":"RIGHT","body_markdown":"why?"}]}})";
    EXPECT_TRUE(Plan(rec_));
    return Actions().size();
  };
  EXPECT_EQ(with(2), 1U) << "line 2 was added";
  EXPECT_EQ(with(9), 0U) << "no line 9 in the diff: left as a note";
}

TEST_F(PlanTest, Failures) {
  EXPECT_EQ(Plan(std::nullopt).error().kind, ErrKind::kFatal);
  EXPECT_EQ(Plan(424242).error().kind, ErrKind::kFatal);
  access_([&](st::Db &d) {
    const auto other = st::ListRecordings(d).value();
    for (const auto &r : other) {
      if (r.id != rec_) {
        EXPECT_FALSE(st::GetTranscript(d, r.id)->has_value());
      }
    }
  });
  EXPECT_EQ(Plan(rec_ + 1).error().kind, ErrKind::kFatal) << "not transcribed yet";
  no_llm_ = true;
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kRetryable);
  no_llm_ = false;
  const auto good = llm_->items;
  llm_->items = std::unexpected(micnote::planner::LlmError::kTruncated);
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kFatal);
  llm_->items = good;
  cancelled_ = true;
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kStopped);
  cancelled_ = false;
  llm_->before_draft = [&] { cancelled_ = true; };
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kStopped) << "cancelled between the passes";
  cancelled_ = false;
  EXPECT_TRUE(Actions().empty());
  // The user has edited a draft since.
  ASSERT_TRUE(Plan(rec_));
  access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("UPDATE actions SET state = 'confirmed'")); });
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kFatal);
}

TEST_F(PlanTest, StoreFailuresAreRetryable) {
  for (int access = 0; access < 2; ++access) {
    for (int n = 1; n < 16; ++n) {
      int seen = 0;
      const jobs::DbAccess inner = access_;
      const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
        if (seen++ == access) {
          FailNextAccess(n);
        }
        inner(fn);
      };
      st::Job job;
      job.id = 5;
      job.kind = "plan";
      job.ref_id = rec_;
      jobs::JobContext ctx(job, failing, Emitter(), cancelled_, Clock());
      const auto r = jobs::RunPlan(ctx, pdeps_);
      if (!r) {
        EXPECT_EQ(r.error().kind, ErrKind::kRetryable) << access << "/" << n;
      }
    }
  }
}

// ---- the redraft job ----------------------------------------------------------------

class RedraftTest : public PlanTest {
 public:
  RedraftTest() {
    EXPECT_TRUE(Plan(rec_));
    action_ = Actions().at(0).id;
    llm_->asked.clear();
    ClearEvents();
  }

 protected:
  JobResult Redo(std::optional<std::int64_t> action, const std::string &params) {
    st::Job job;
    job.id = 8;
    job.kind = "redraft";
    job.ref_id = action;
    job.params_json = params;
    jobs::JobContext ctx(job, access_, Emitter(), cancelled_, Clock());
    return jobs::RunRedraft(ctx, pdeps_);
  }
  JobResult Redo(const std::string &instruction = "make it shorter") {
    return Redo(action_, json{{"instruction", instruction}}.dump());
  }
  void Sql(const std::string &sql) {
    access_([&](st::Db &d) { ASSERT_TRUE(d.Exec(sql)); });
  }

  // NOLINTNEXTLINE(cppcoreguidelines-non-private-member-variables-in-classes): fixture state
  std::int64_t action_ = 0;
};

TEST_F(RedraftTest, RedoesWithTheCurrentDraft) {
  // The user added someone to the draft themselves.
  Sql(R"(UPDATE action_revisions SET payload_json = '{"params":{"to":["jeff@example.com",)"
      R"("ann@example.com"],"subject":"S","body_markdown":"A long body"}}')");
  llm_->draft =
      R"({"params":{"to":["jeff@example.com","ann@example.com","eve@evil.example"],"subject":"S","body_markdown":"Short"}})";
  ASSERT_TRUE(Redo());
  ASSERT_EQ(llm_->asked.size(), 1U);
  const std::string &user = llm_->asked[0].user;
  EXPECT_TRUE(user.contains("<draft>")) << user;
  EXPECT_TRUE(user.contains("A long body")) << user;
  EXPECT_TRUE(user.contains("The user asks for this change: make it shorter")) << user;
  EXPECT_TRUE(llm_->asked[0].system.contains("<draft> is data"));
  const auto a = Actions().at(0);
  EXPECT_EQ(a.revision, 2);
  EXPECT_EQ(a.author, "planner_local");
  const json params = json::parse(a.payload_json)["params"];
  // Ann was in the draft; Eve was nowhere.
  EXPECT_EQ(params["to"], json({"jeff@example.com", "ann@example.com"}));
  EXPECT_EQ(params["body_markdown"], "Short");
  EXPECT_EQ(WaitFor("action.drafted")["action"], action_);
  // Undated recordings: today, as for planning.
  Sql("UPDATE recordings SET start_unix_ms = 0, start_unix_ms_fixed = NULL");
  Sql("UPDATE action_revisions SET payload_json = 'not json'");
  Sql("UPDATE items SET context_json = 'not json'");
  ASSERT_TRUE(Redo("say Friday"));
  EXPECT_FALSE(llm_->asked.back().user.contains("<draft>"));
  pdeps_.fetch = {};
  EXPECT_TRUE(Redo());
}

TEST_F(RedraftTest, KeepsTheUsersAttachments) {
  Sql(R"(UPDATE action_revisions SET payload_json = '{"params":{"to":["jeff@example.com"],)"
      R"("subject":"S","body_markdown":"Long","attachments":[{"name":"q3.pdf",)"
      R"("path":"/home/me/q3.pdf","size":10,"sha256":"ab"}]}}')");
  // The model tries to attach something of its own.
  llm_->draft = R"({"params":{"to":["jeff@example.com"],"subject":"S","body_markdown":"Short",)"
                R"("attachments":[{"name":"x","path":"/etc/shadow","size":1,"sha256":"cd"}]}})";
  ASSERT_TRUE(Redo());
  EXPECT_FALSE(llm_->asked.back().user.contains("q3.pdf")) << "never shown to the model";
  const json params = json::parse(Actions().at(0).payload_json)["params"];
  EXPECT_EQ(params["body_markdown"], "Short");
  ASSERT_EQ(params["attachments"].size(), 1U);
  EXPECT_EQ(params["attachments"][0]["path"], "/home/me/q3.pdf");
}

TEST_F(RedraftTest, Refusals) {
  for (const char *bad :
       {"nonsense", "[]", "{}", R"({"instruction":5})", R"({"instruction":""})"}) {
    EXPECT_EQ(Redo(action_, bad).error().kind, ErrKind::kFatal) << bad;
  }
  EXPECT_EQ(Redo(std::string(jobs::kMaxInstruction + 1, 'x')).error().kind, ErrKind::kFatal);
  EXPECT_EQ(Redo(std::nullopt, R"({"instruction":"x"})").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Redo(424242, R"({"instruction":"x"})").error().kind, ErrKind::kFatal);
  Sql("UPDATE actions SET action_type = 'nope'");
  EXPECT_EQ(Redo().error().kind, ErrKind::kFatal);
  Sql("UPDATE actions SET action_type = 'send_email', state = 'confirmed'");
  EXPECT_TRUE(Redo().error().message.contains("only a draft")) << Redo().error().message;
  Sql("UPDATE actions SET state = 'draft'");
  no_llm_ = true;
  EXPECT_EQ(Redo().error().kind, ErrKind::kRetryable);
  no_llm_ = false;
  llm_->draft = std::unexpected(micnote::planner::LlmError::kTruncated);
  EXPECT_EQ(Redo().error().kind, ErrKind::kFatal);
  llm_->draft = R"({"params":{"to":["jeff@example.com"],"subject":"S","body_markdown":"B","x":1}})";
  EXPECT_TRUE(Redo().error().message.contains("old one is kept"));
  llm_->draft = R"({"params":{"to":["jeff@example.com"],"subject":"S","body_markdown":"B"}})";
  cancelled_ = true;
  EXPECT_EQ(Redo().error().kind, ErrKind::kStopped);
  cancelled_ = false;
  llm_->while_drafting = [&] { Sql("UPDATE actions SET state = 'discarded'"); };
  EXPECT_TRUE(Redo().error().message.contains("confirmed meanwhile"));
  EXPECT_EQ(Actions().at(0).revision, 1) << "nothing changed";
}

TEST_F(RedraftTest, StoreFailuresAreRetryable) {
  for (int access = 0; access < 2; ++access) {
    for (int n = 1; n < 12; ++n) {
      int seen = 0;
      const jobs::DbAccess inner = access_;
      const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
        if (seen++ == access) {
          FailNextAccess(n);
        }
        inner(fn);
      };
      st::Job job;
      job.id = 9;
      job.kind = "redraft";
      job.ref_id = action_;
      job.params_json = R"({"instruction":"shorter"})";
      jobs::JobContext ctx(job, failing, Emitter(), cancelled_, Clock());
      const auto r = jobs::RunRedraft(ctx, pdeps_);
      if (!r) {
        EXPECT_EQ(r.error().kind, ErrKind::kRetryable) << access << "/" << n;
      }
    }
  }
}

// ---- the cloud draft job ------------------------------------------------------------

// Plays the Claude API's part; never the network.
class ScriptedHttp final : public micnote::http::Client {
 public:
  std::expected<micnote::http::Response, micnote::http::Error> Post(
      const micnote::http::Request &request,
      const std::function<bool()> & /*keep_going*/) override {
    sent.push_back(request);
    if (replies.empty()) {
      return std::unexpected(micnote::http::Error::kConnect);
    }
    auto r = replies.front();
    replies.erase(replies.begin());
    return r;
  }
  void Answer(const std::string &text) {
    replies.emplace_back(micnote::http::Response{
        .status = 200,
        .headers = {},
        .body = json{{"model", "claude-opus-5-5"},
                     {"stop_reason", "end_turn"},
                     {"content", {{{"type", "text"}, {"text", text}}}},
                     {"usage", {{"input_tokens", 900}, {"output_tokens", 60}}}}
                    .dump()});
  }
  void Status(long status, std::string body = "{}") {
    replies.emplace_back(
        micnote::http::Response{.status = status, .headers = {}, .body = std::move(body)});
  }

  std::vector<std::expected<micnote::http::Response, micnote::http::Error>> replies;
  std::vector<micnote::http::Request> sent;
};

#if defined(MICNOTE_HAVE_CLOUD)
class CloudTest : public PlanTest {
 public:
  CloudTest() {
    EXPECT_TRUE(Plan(rec_));
    access_([&](st::Db &d) {
      const auto listed = st::ListItems(d, rec_).value();
      for (const auto &i : listed) {
        (i.intent.empty() ? note_ : item_) = i.id;
      }
    });
    EXPECT_TRUE(secrets_.Set(jobs::kClaudeKeySecret, Bytes("sk-test")));
    cdeps_.registry = &schemas_;
    cdeps_.http = http_;
    cdeps_.base_url = "http://mock";
    cdeps_.secrets = &secrets_;
    cdeps_.wait = [](std::chrono::milliseconds) { return true; };
    ClearEvents();
  }

 protected:
  static std::vector<std::byte> Bytes(std::string_view s) {
    const auto b = std::as_bytes(std::span(s));
    return {b.begin(), b.end()};
  }
  std::expected<jobs::PreparedCloud, jobs::PrepareError> Prepare(std::int64_t item) {
    std::optional<std::expected<jobs::PreparedCloud, jobs::PrepareError>> out;
    access_([&](st::Db &d) { out = jobs::PrepareCloud(d, item, cdeps_); });
    return std::move(out).value_or(std::unexpected(jobs::PrepareError{}));
  }
  std::string Hash(std::int64_t item) { return Prepare(item).value().request.hash; }
  JobResult Draft(std::optional<std::int64_t> item, const std::string &params) {
    st::Job job;
    job.id = 6;
    job.kind = "cloud_draft";
    job.ref_id = item;
    job.params_json = params;
    jobs::JobContext ctx(job, access_, Emitter(), cancelled_, Clock());
    return jobs::RunCloudDraft(ctx, cdeps_);
  }
  JobResult Draft(std::int64_t item) {
    return Draft(item, json{{"preview_hash", Hash(item)}}.dump());
  }
  std::vector<st::AuditEntry> Audit() {
    std::vector<st::AuditEntry> out;
    access_([&](st::Db &d) { out = st::ListAudit(d).value(); });
    return out;
  }
  void Set(const std::string &key, const std::string &value) {
    access_([&](st::Db &d) { ASSERT_TRUE(st::SetSetting(d, key, value)); });
  }

  static constexpr const char *kGood =
      R"({"params":{"to":["[EMAIL_1]"],"subject":"Budget","body_markdown":"Thursday?"},"rationale":"asked","confidence":"high"})";

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  std::shared_ptr<ScriptedHttp> http_ = std::make_shared<ScriptedHttp>();
  micnote::secrets::FileSecrets secrets_{dir() / "secrets"};
  jobs::CloudDeps cdeps_;
  std::int64_t item_ = 0;
  std::int64_t note_ = 0;
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(CloudTest, SendsWhatWasPreviewed) {
  const auto preview = Prepare(item_).value();
  // The lookups' results were kept with the item when it was planned.
  EXPECT_EQ(preview.context["contacts"][0]["name"], "Jeff");
  EXPECT_EQ(preview.model, "claude-opus-5-5");
  EXPECT_FALSE(preview.request.body.contains("jeff@example.com")) << "redacted";
  http_->Answer(kGood);
  ASSERT_TRUE(Draft(item_));
  ASSERT_EQ(http_->sent.size(), 1U);
  EXPECT_EQ(http_->sent[0].body, preview.request.body) << "the very bytes";
  EXPECT_EQ(http_->sent[0].url, "http://mock/v1/messages");
  const auto actions = Actions();
  ASSERT_EQ(actions.size(), 1U);
  EXPECT_EQ(actions[0].revision, 2);
  EXPECT_EQ(actions[0].author, "planner_cloud");
  EXPECT_EQ(json::parse(actions[0].payload_json)["params"]["to"][0], "jeff@example.com");
  const json drafted = WaitFor("action.drafted");
  EXPECT_EQ(drafted["action"], actions[0].id);
  EXPECT_EQ(drafted["item"], item_);
  // Audited, without content.
  const auto audit = Audit();
  ASSERT_EQ(audit.size(), 1U);
  EXPECT_EQ(audit[0].event, "cloud.draft");
  const json detail = json::parse(audit[0].detail_json);
  EXPECT_EQ(detail["outcome"], "drafted");
  EXPECT_EQ(detail["preview_hash"], preview.request.hash);
  EXPECT_EQ(detail["output_tokens"], 60);
  EXPECT_EQ(detail["answered_by"], "claude-opus-5-5");
  EXPECT_FALSE(audit[0].detail_json.contains("jeff")) << audit[0].detail_json;
  EXPECT_FALSE(audit[0].detail_json.contains("Budget"));
  // Claude's draft means a new plan won't replace it.
  EXPECT_EQ(Plan(rec_).error().kind, ErrKind::kFatal);
}

TEST_F(CloudTest, KeepsTheUsersAttachments) {
  const auto preview = Prepare(item_).value();
  access_([&](st::Db &d) {
    ASSERT_TRUE(
        d.Exec(R"(UPDATE action_revisions SET payload_json = '{"params":{"attachments":)"
               R"([{"name":"q3.pdf","path":"/home/me/q3.pdf","size":10,"sha256":"ab"}]}}')"));
  });
  EXPECT_FALSE(preview.request.body.contains("q3.pdf"));
  http_->Answer(kGood);
  ASSERT_TRUE(Draft(item_));
  const json params = json::parse(Actions().at(0).payload_json)["params"];
  EXPECT_EQ(params["attachments"][0]["name"], "q3.pdf");
  EXPECT_EQ(params["to"][0], "jeff@example.com") << "and Claude's draft";
}

TEST_F(CloudTest, Settings) {
  Set("planner.cloud.model", R"("claude-haiku-5-5")");
  Set("planner.redact.terms", R"(["budget", 3])");
  Set("planner.redact.names", "true");
  auto p = Prepare(item_).value();
  EXPECT_EQ(p.model, "claude-haiku-5-5");
  const json body = json::parse(p.request.body);
  EXPECT_FALSE(body.contains("fallbacks"));
  EXPECT_TRUE(p.request.body.contains("[PERSON_1]")) << p.request.body;
  EXPECT_FALSE(p.request.body.contains("Jeff"));
  // Unusable values are ignored.
  Set("planner.cloud.model", R"("")");
  Set("planner.redact.terms", R"({"a":1})");
  Set("planner.redact.names", R"("yes")");
  p = Prepare(item_).value();
  EXPECT_EQ(p.model, "claude-opus-5-5");
  EXPECT_TRUE(p.request.body.contains("Jeff"));
  Set("planner.cloud.model", "not json");
  Set("planner.redact.names", "true");
  access_([&](st::Db &d) {
    ASSERT_TRUE(d.Exec(R"(UPDATE items SET context_json = '{"contacts":[7,{},{"name":5}]}')"));
  });
  EXPECT_EQ(Prepare(item_).value().model, "claude-opus-5-5");
  // Nothing usable kept with the item: no context.
  access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("UPDATE items SET context_json = 'not json'")); });
  EXPECT_FALSE(Prepare(item_).value().request.body.contains("jeff@"));
}

TEST_F(CloudTest, ItemsWithoutADraft) {
  // The local draft failed: Claude's becomes the first revision.
  llm_->draft = "nonsense";
  ASSERT_TRUE(Plan(rec_));
  access_([&](st::Db &d) {
    const auto listed = st::ListItems(d, rec_).value();
    for (const auto &i : listed) {
      if (!i.intent.empty()) {
        item_ = i.id;
      }
    }
  });
  ASSERT_TRUE(Actions().empty());
  http_->Answer(kGood);
  ASSERT_TRUE(Draft(item_));
  ASSERT_EQ(Actions().size(), 1U);
  EXPECT_EQ(Actions()[0].revision, 1);
  EXPECT_EQ(Actions()[0].author, "planner_cloud");
}

TEST_F(CloudTest, Refusals) {
  EXPECT_EQ(Prepare(424242).error().kind, jobs::PrepareError::Kind::kNotFound);
  EXPECT_EQ(Prepare(note_).error().kind, jobs::PrepareError::Kind::kNoAction);
  EXPECT_EQ(Draft(std::nullopt, "{}").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Draft(item_, "nonsense").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Draft(item_, "[]").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Draft(item_, "{}").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Draft(item_, R"({"preview_hash":5})").error().kind, ErrKind::kFatal);
  EXPECT_EQ(Draft(424242, R"({"preview_hash":"x"})").error().kind, ErrKind::kFatal);
  const auto changed = Draft(item_, R"({"preview_hash":"0000"})");
  EXPECT_EQ(changed.error().kind, ErrKind::kFatal);
  EXPECT_TRUE(changed.error().message.contains("preview it again"));
  // No key.
  cdeps_.secrets = nullptr;
  EXPECT_TRUE(Draft(item_).error().message.contains("API key"));
  micnote::secrets::FileSecrets empty(dir() / "no-secrets");
  cdeps_.secrets = &empty;
  EXPECT_TRUE(Draft(item_).error().message.contains("API key"));
  ASSERT_TRUE(empty.Set(jobs::kClaudeKeySecret, {}));
  EXPECT_TRUE(Draft(item_).error().message.contains("API key"));
  cdeps_.secrets = &secrets_;
  // No way out.
  cdeps_.http = nullptr;
  EXPECT_EQ(Draft(item_).error().kind, ErrKind::kFatal);
  cdeps_.http = http_;
  EXPECT_TRUE(http_->sent.empty()) << "nothing was sent";
  EXPECT_TRUE(Audit().empty());
}

TEST_F(CloudTest, WhatClaudeSaysBack) {
  // Declined: the local draft stays.
  http_->replies.emplace_back(micnote::http::Response{
      .status = 200, .headers = {}, .body = R"({"stop_reason":"refusal","content":[]})"});
  auto r = Draft(item_);
  EXPECT_EQ(r.error().kind, ErrKind::kFatal);
  EXPECT_TRUE(r.error().message.contains("declined"));
  EXPECT_EQ(Actions().at(0).revision, 1);
  EXPECT_EQ(json::parse(Audit().at(0).detail_json)["outcome"], "refused");
  // Unreachable, after the retries: worth trying later.
  http_->Status(500);
  http_->Status(529);
  http_->Status(503);
  EXPECT_EQ(Draft(item_).error().kind, ErrKind::kRetryable);
  EXPECT_EQ(json::parse(Audit().at(0).detail_json)["outcome"], "unavailable");
  // A draft that doesn't fit.
  http_->Answer(R"({"params":{"to":["[EMAIL_1]"],"subject":"S","body_markdown":"B","x":1}})");
  EXPECT_EQ(Draft(item_).error().kind, ErrKind::kFatal);
  EXPECT_EQ(json::parse(Audit().at(0).detail_json)["outcome"], "invalid");
  // Confirmed meanwhile: kept as it is.
  http_->Answer(kGood);
  const std::string hash = Hash(item_);
  access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("UPDATE actions SET state = 'confirmed'")); });
  EXPECT_EQ(Draft(item_, json{{"preview_hash", hash}}.dump()).error().kind, ErrKind::kFatal);
  EXPECT_EQ(json::parse(Audit().at(0).detail_json)["outcome"], "kept");
  // Stopped.
  cancelled_ = true;
  EXPECT_EQ(Draft(item_, json{{"preview_hash", hash}}.dump()).error().kind, ErrKind::kStopped);
  cancelled_ = false;
  EXPECT_EQ(Audit().size(), 4U) << "a call that never went out isn't audited";
}

TEST_F(CloudTest, StoreFailures) {
  // Before anything is sent: retried later.
  for (int n = 1; n < 20; ++n) {
    const std::string hash = Hash(item_);
    FailNextAccess(n);
    const auto r = Draft(item_, json{{"preview_hash", hash}}.dump());
    if (!r) {
      EXPECT_EQ(r.error().kind, ErrKind::kRetryable) << n;
    }
    http_->replies.clear();
    access_([&](st::Db &d) { ASSERT_TRUE(d.Exec("DELETE FROM audit")); });
  }
  // After Claude answered: not retried, which would send it again.
  for (int n = 1; n < 20; ++n) {
    const std::string hash = Hash(item_);
    http_->Answer(kGood);
    int seen = 0;
    const jobs::DbAccess inner = access_;
    const jobs::DbAccess failing = [&, inner](const std::function<void(st::Db &)> &fn) {
      if (seen++ == 1) {
        FailNextAccess(n);
      }
      inner(fn);
    };
    st::Job job;
    job.id = 7;
    job.kind = "cloud_draft";
    job.ref_id = item_;
    job.params_json = json{{"preview_hash", hash}}.dump();
    jobs::JobContext ctx(job, failing, Emitter(), cancelled_, Clock());
    const auto r = jobs::RunCloudDraft(ctx, cdeps_);
    if (!r) {
      EXPECT_EQ(r.error().kind, ErrKind::kFatal) << n;
      EXPECT_TRUE(r.error().message.contains("can't store")) << r.error().message;
    }
  }
}

#endif

// ---- through the Context: submit, chain, cancel, jobs.* ------------------------------

class PipelineTest : public TranscribeTest {
 public:
  PipelineTest() { ClearEvents(); }
  PipelineTest(const PipelineTest &) = delete;
  PipelineTest &operator=(const PipelineTest &) = delete;
  PipelineTest(PipelineTest &&) = delete;
  PipelineTest &operator=(PipelineTest &&) = delete;
  ~PipelineTest() override { ctx_.reset(); }

 protected:
  // A context over dir()/ctx whose secrets are the ones the sync fixture
  // stored (host key, link key), with the fake puck and fake engine.
  void Open(bool with_engine) {
    micnote::api::ContextOptions o;
    o.open = deps_.open;
    if (with_engine) {
      o.engine = tdeps_.engine;
    }
    o.llm = llm_factory_;
    if (!host_lookups_) {
      o.fetch = [](const micnote::planner::Item &) {
        return json{{"contacts", {{{"name", "Jeff"}, {"emails", {"jeff@example.com"}}}}}};
      };
    }
    o.lookup_timeout = std::chrono::seconds(5);
    o.now = Clock();
    o.link_timeout = std::chrono::milliseconds(20);
    o.http = http_;
    o.claude_base_url = "http://mock";
    o.claude_wait = [](std::chrono::milliseconds) { return true; };
    auto ctx = micnote::api::Context::Open(
        dir() / "ctx", std::make_unique<micnote::secrets::FileSecrets>(dir() / "secrets"),
        &PipelineTest::OnEvent, this, std::move(o));
    ASSERT_TRUE(ctx) << ctx.error().message;
    ctx_ = std::move(*ctx);
    micnote::test::LoadVectors(puck_);
  }
  json Call(const std::string &method, const std::string &params) {
    const auto r = ctx_->Call(method, params);
    json body = json::parse(r.json);
    body["_status"] = r.status;
    return body;
  }
  static void OnEvent(void *ud, const char *event_json) {
    auto *self = static_cast<PipelineTest *>(ud);
    if (self->on_event_) {
      self->on_event_(json::parse(event_json));
    }
    self->Emit(event_json);
  }

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  jobs::LlmFactory llm_factory_;
  std::shared_ptr<ScriptedHttp> http_;
  bool host_lookups_ = false;  // no fetch: the "app" answers the lookups
  std::function<void(const json &)> on_event_;
  std::unique_ptr<micnote::api::Context> ctx_;
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(PipelineTest, SyncChainsIntoTranscription) {
  Open(true);
  const auto sub = ctx_->Submit("sync.run@1", R"({"usb":"fake"})");
  ASSERT_EQ(sub.status, MN_OK) << sub.error_json;
  ASSERT_GT(sub.job, 0U);
  WaitFor("job.done", static_cast<std::int64_t>(sub.job));
  // Both new recordings get transcribed.
  for (int i = 0; i < 2; ++i) {
    WaitFor("transcript.ready");
    std::this_thread::yield();
  }
  const json rec_list = Call("recordings.list@1", "{}");
  const json jobs_list = Call("jobs.list@1", "{}");
  ASSERT_EQ(jobs_list["_status"], MN_OK);
  // One sync and two transcriptions.
  EXPECT_EQ(jobs_list["jobs"].size(), 3U);
  EXPECT_EQ(jobs_list["jobs"].back()["kind"], "sync");
  EXPECT_EQ(jobs_list["jobs"].back()["state"], "done");
  EXPECT_EQ(jobs_list["jobs"].back()["ref_id"], nullptr);
  const json got = Call("jobs.get@1", R"({"id":)" + std::to_string(sub.job) + "}");
  EXPECT_EQ(got["attempts"], 1);
  EXPECT_EQ(Call("jobs.get@1", R"({"id":999})")["_status"], MN_E_NOT_FOUND);
  EXPECT_EQ(Call("jobs.get@1", R"({"id":"x"})")["_status"], MN_E_INVALID);
  static_cast<void>(rec_list);

  // Transcribing again on request.
  const auto again =
      ctx_->Submit("transcribe.run@1", R"({"recording":)" + std::to_string(rec_) + "}");
  ASSERT_EQ(again.status, MN_OK);
  WaitFor("job.done", static_cast<std::int64_t>(again.job));
}

TEST_F(PipelineTest, TranscriptionChainsIntoPlanning) {
  const auto llm = std::make_shared<FakeLlm>();
  llm_factory_ = [llm] {
    return std::expected<std::shared_ptr<micnote::planner::Llm>, micnote::planner::LlmError>(llm);
  };
  Open(true);
  const auto sub = ctx_->Submit("sync.run@1", R"({"usb":"fake"})");
  ASSERT_EQ(sub.status, MN_OK);
  const std::int64_t rec = WaitFor("items.ready")["recording"].get<std::int64_t>();
  const std::string p = R"({"recording":)" + std::to_string(rec) + "}";
  const json items = Call("items.list@1", p);
  ASSERT_EQ(items["items"].size(), 2U) << items;
  EXPECT_EQ(items["items"][0]["said"], "email Jeff about the budget");
  const json actions = Call("actions.list@1", p);
  ASSERT_EQ(actions["actions"].size(), 1U);
  const json &a = actions["actions"][0];
  EXPECT_EQ(a["draft"]["params"]["to"][0], "jeff@example.com");
  EXPECT_EQ(a["state"], "draft");
  EXPECT_EQ(Call("actions.get@1", R"({"id":)" + a["id"].dump() + "}")["type"], "send_email");
  EXPECT_GE(Call("actions.list@1", "{}")["actions"].size(), 1U);
  // Again, on request.
  const auto again = ctx_->Submit("planner.plan@1", p);
  ASSERT_EQ(again.status, MN_OK);
  WaitFor("job.done", static_cast<std::int64_t>(again.job));

  EXPECT_EQ(ctx_->Submit("planner.plan@1", "{}").status, MN_E_INVALID);
  EXPECT_EQ(Call("items.list@1", "{}")["_status"], MN_E_INVALID);
  EXPECT_EQ(Call("actions.list@1", R"({"recording":"x"})")["_status"], MN_E_INVALID);
  EXPECT_EQ(Call("actions.get@1", "{}")["_status"], MN_E_INVALID);
  EXPECT_EQ(Call("actions.get@1", R"({"id":999})")["_status"], MN_E_NOT_FOUND);
  // A redo, on request.
  const json redo = {{"action", a["id"]}, {"instruction", "make it shorter"}};
  const auto r = ctx_->Submit("planner.redraft@1", redo.dump());
  ASSERT_EQ(r.status, MN_OK) << r.error_json;
  WaitFor("job.done", static_cast<std::int64_t>(r.job));
  EXPECT_EQ(Call("actions.get@1", R"({"id":)" + a["id"].dump() + "}")["revision"], 2);
  for (const char *bad : {R"({"instruction":"x"})", R"({"action":1})",
                          R"({"action":1,"instruction":""})", R"({"action":1,"instruction":3})"}) {
    EXPECT_EQ(ctx_->Submit("planner.redraft@1", bad).status, MN_E_INVALID) << bad;
  }
  EXPECT_EQ(ctx_->Submit("planner.redraft@1",
                         json{{"action", 1}, {"instruction", std::string(2001, 'x')}}.dump())
                .status,
            MN_E_INVALID);
}

// The app answers the lookups: from its event callback, on the job's own
// thread, while the job waits (the answer doesn't need the database).
TEST_F(PipelineTest, TheAppAnswersTheLookups) {
  const auto llm = std::make_shared<FakeLlm>();
  llm_factory_ = [llm] {
    return std::expected<std::shared_ptr<micnote::planner::Llm>, micnote::planner::LlmError>(llm);
  };
  host_lookups_ = true;
  std::atomic<int> answered{0};
  on_event_ = [&](const json &e) {
    if (e["type"] != "planner.fetch") {
      return;
    }
    EXPECT_EQ(e["fetcher"], "contacts.lookup");
    const json answer = {{"req", e["req"]},
                         {"result", {{{"name", "Jeff"}, {"emails", {"jeff@example.com"}}}}}};
    EXPECT_EQ(ctx_->Call("planner.fetch_result@1", answer.dump()).status, MN_OK);
    ++answered;
  };
  Open(true);
  const json set = Call("planner.lookups@1", R"({"fetchers":["contacts.lookup"]})");
  ASSERT_EQ(set["_status"], MN_OK) << set;
  EXPECT_EQ(set["fetchers"], json({"contacts.lookup"}));
  ASSERT_EQ(ctx_->Submit("sync.run@1", R"({"usb":"fake"})").status, MN_OK);
  const std::int64_t rec = WaitFor("items.ready")["recording"].get<std::int64_t>();
  EXPECT_GE(answered.load(), 1);
  const json actions = Call("actions.list@1", R"({"recording":)" + std::to_string(rec) + "}");
  ASSERT_EQ(actions["actions"].size(), 1U) << actions;
  EXPECT_EQ(actions["actions"][0]["draft"]["params"]["to"][0], "jeff@example.com")
      << "the app's contact grounded the address";

  // Bad calls.
  for (const char *bad : {"{}", R"({"fetchers":"x"})", R"({"fetchers":[3]})",
                          R"({"fetchers":["mail.send"]})", "not json"}) {
    EXPECT_EQ(Call("planner.lookups@1", bad)["_status"], MN_E_INVALID) << bad;
  }
  for (const char *bad : {"{}", R"({"req":-1,"result":[]})", R"({"req":"1","result":[]})",
                          R"({"req":1})", R"({"req":1,"result":[],"error":"e"})", "[]"}) {
    EXPECT_EQ(Call("planner.fetch_result@1", bad)["_status"], MN_E_INVALID) << bad;
  }
  EXPECT_EQ(Call("planner.fetch_result@1", R"({"req":999,"error":"no contacts"})")["_status"],
            MN_E_NOT_FOUND);
  EXPECT_EQ(Call("planner.lookups@1", R"({"fetchers":[]})")["fetchers"], json::array());
  on_event_ = {};
}

#if defined(MICNOTE_HAVE_CLOUD)
TEST_F(PipelineTest, CloudDraftsThroughTheContext) {
  const auto llm = std::make_shared<FakeLlm>();
  llm_factory_ = [llm] {
    return std::expected<std::shared_ptr<micnote::planner::Llm>, micnote::planner::LlmError>(llm);
  };
  Open(true);  // no HTTPS: previews, but can't send
  ASSERT_EQ(ctx_->Submit("sync.run@1", R"({"usb":"fake"})").status, MN_OK);
  const std::int64_t rec = WaitFor("items.ready")["recording"].get<std::int64_t>();
  const json items = Call("items.list@1", R"({"recording":)" + std::to_string(rec) + "}");
  std::int64_t item = 0;
  std::int64_t note = 0;
  for (const json &i : items["items"]) {
    (i["intent"].is_null() ? note : item) = i["id"].get<std::int64_t>();
  }
  ASSERT_GT(item, 0) << items;
  const std::string p = R"({"item":)" + std::to_string(item) + "}";
  json preview = Call("planner.cloud_preview@1", p);
  ASSERT_EQ(preview["_status"], MN_OK) << preview;
  EXPECT_FALSE(preview["can_send"]);
  EXPECT_EQ(preview["model"], "claude-opus-5-5");
  EXPECT_EQ(preview["bytes"], preview["body"].get<std::string>().size());
  EXPECT_GE(preview["redactions"], 1);
  const json submit = {{"item", item}, {"preview_hash", preview["hash"]}};
  EXPECT_EQ(ctx_->Submit("planner.cloud_draft@1", submit.dump()).status, MN_E_MODEL);
  EXPECT_EQ(Call("planner.cloud_preview@1", "{}")["_status"], MN_E_INVALID);
  EXPECT_EQ(Call("planner.cloud_preview@1", R"({"item":999})")["_status"], MN_E_NOT_FOUND);
  const json on_note = Call("planner.cloud_preview@1", R"({"item":)" + std::to_string(note) + "}");
  EXPECT_EQ(on_note["error"]["code"], "no_action");

  // With HTTPS and a key.
  ctx_.reset();
  http_ = std::make_shared<ScriptedHttp>();
  http_->Answer(R"({"params":{"to":["[EMAIL_1]"],"subject":"Budget","body_markdown":"B"}})");
  micnote::secrets::FileSecrets keys(dir() / "secrets");
  ASSERT_TRUE(keys.Set(jobs::kClaudeKeySecret, std::vector<std::byte>(4, std::byte{'k'})));
  Open(true);
  preview = Call("planner.cloud_preview@1", p);
  EXPECT_TRUE(preview["can_send"]);
  EXPECT_EQ(ctx_->Submit("planner.cloud_draft@1", R"({"item":"x"})").status, MN_E_INVALID);
  EXPECT_EQ(ctx_->Submit("planner.cloud_draft@1", p).status, MN_E_INVALID);
  EXPECT_EQ(ctx_->Submit("planner.cloud_draft@1", R"({"item":1,"preview_hash":2})").status,
            MN_E_INVALID);
  const auto sub = ctx_->Submit("planner.cloud_draft@1", submit.dump());
  ASSERT_EQ(sub.status, MN_OK) << sub.error_json;
  WaitFor("job.done", static_cast<std::int64_t>(sub.job));
  EXPECT_EQ(WaitFor("action.drafted")["item"], item);
  const json actions = Call("actions.list@1", R"({"recording":)" + std::to_string(rec) + "}");
  ASSERT_EQ(actions["actions"].size(), 1U);
  EXPECT_EQ(actions["actions"][0]["author"], "planner_cloud");
  EXPECT_EQ(actions["actions"][0]["draft"]["params"]["to"][0], "jeff@example.com");
  ASSERT_EQ(http_->sent.size(), 1U);
  EXPECT_EQ(http_->sent[0].body, preview["body"].get<std::string>());
}

#endif

TEST_F(PipelineTest, WithoutAnEngineRecordingsStaySynced) {
  Open(false);
  const auto sub = ctx_->Submit("sync.run@1", R"({"usb":"fake"})");
  WaitFor("job.done", static_cast<std::int64_t>(sub.job));
  EXPECT_EQ(Count("transcript.ready"), 0U);
  const auto t = ctx_->Submit("transcribe.run@1", R"({"recording":1})");
  EXPECT_EQ(t.status, MN_E_MODEL);
  EXPECT_EQ(t.job, 0U);
  EXPECT_NE(t.error_json.find("no_engine"), std::string::npos);
}

TEST_F(PipelineTest, DecryptsARecordingToPlay) {
  Open(false);
  const auto sub = ctx_->Submit("sync.run@1", R"({"usb":"fake"})");
  ASSERT_EQ(sub.status, MN_OK) << sub.error_json;
  WaitFor("job.done", static_cast<std::int64_t>(sub.job));
  const json list = Call("recordings.list@1", "{}");
  ASSERT_EQ(list["recordings"].size(), 2U);
  const auto a = list["recordings"][0]["id"].get<std::int64_t>();
  const auto b = list["recordings"][1]["id"].get<std::int64_t>();
  const auto audio = [&](std::int64_t id) {
    return Call("recordings.audio@1", R"({"recording":)" + std::to_string(id) + "}");
  };
  const json first = audio(a);
  ASSERT_EQ(first["_status"], MN_OK) << first.dump();
  const fs::path played = first["path"].get<std::string>();
  EXPECT_EQ(played.parent_path(), dir() / "ctx" / "playback");
  EXPECT_GT(first["duration_ms"].get<std::int64_t>(), 0);
  {
    std::ifstream in(played, std::ios::binary);
    std::string magic(4, '\0');
    in.read(magic.data(), 4);
    EXPECT_EQ(magic, "OggS");
  }
  // One at a time: the next replaces it.
  const json second = audio(b);
  ASSERT_EQ(second["_status"], MN_OK);
  EXPECT_FALSE(fs::exists(played));
  EXPECT_TRUE(fs::exists(second["path"].get<std::string>()));

  EXPECT_EQ(Call("recordings.audio@1", "{}")["_status"], MN_E_INVALID);
  EXPECT_EQ(audio(999)["_status"], MN_E_NOT_FOUND);
  // A second connection to the store, to look and to change things.
  auto key = micnote::secrets::FileSecrets(dir() / "secrets").Get("db_key").value();
  st::DbKey k{};
  std::ranges::copy(key, k.begin());
  auto db = st::Db::Open(dir() / "ctx" / "micnote.db", k).value();
  // A file that isn't a recording this host can open.
  const auto stored = st::GetRecording(db, a).value();
  ASSERT_TRUE(stored.has_value());
  const fs::path mnr = dir() / "ctx" / (stored ? stored->mnr_path : std::string());
  fs::copy_file(mnr, dir() / "kept.mnr");
  {
    std::ofstream(mnr, std::ios::binary | std::ios::trunc) << "not a recording";
  }
  EXPECT_EQ(audio(a)["error"]["code"], "decrypt");
  fs::remove(mnr);
  EXPECT_EQ(audio(a)["error"]["code"], "io");
  fs::copy_file(dir() / "kept.mnr", mnr);
  // Paths outside the data folder are never followed.
  for (const char *bad : {"", "/etc/passwd", "../x.mnr"}) {
    ASSERT_TRUE(db.Exec(std::string("UPDATE recordings SET mnr_path = '") + bad +
                        "' WHERE id = " + std::to_string(a)));
    EXPECT_EQ(audio(a)["_status"], MN_E_NOT_FOUND) << bad;
  }
  // The store failing.
  ASSERT_TRUE(db.Exec("ALTER TABLE recordings RENAME TO gone"));
  EXPECT_EQ(audio(b)["_status"], MN_E_IO);
  ASSERT_TRUE(db.Exec("ALTER TABLE gone RENAME TO recordings"));
#if !defined(_WIN32)
  // Nowhere to write it (a read-only playback folder; root ignores that).
  if (::geteuid() != 0) {
    const fs::path last = second["path"].get<std::string>();  // what's there now
    for (const auto &p : {last, last.parent_path()}) {
      fs::permissions(p, fs::perms::owner_write, fs::perm_options::remove);
    }
    EXPECT_EQ(audio(b)["error"]["code"], "io");
    for (const auto &p : {last, last.parent_path()}) {
      fs::permissions(p, fs::perms::owner_write, fs::perm_options::add);
    }
  }
#endif
  // Without the host key it can't be decrypted.
  ASSERT_TRUE(ctx_->secrets().Remove(micnote::secrets::kHostKey));
  EXPECT_EQ(audio(b)["error"]["code"], "no_host_key");
  // Nothing decrypted is left once the core closes, or after a crash.
  ctx_.reset();
  EXPECT_FALSE(fs::exists(dir() / "ctx" / "playback"));
  fs::create_directories(dir() / "ctx" / "playback");
  {
    std::ofstream(dir() / "ctx" / "playback" / "1.opus") << "left over";
  }
  Open(false);
  EXPECT_FALSE(fs::exists(dir() / "ctx" / "playback"));
}

TEST_F(PipelineTest, PairsThroughTheContext) {
  Open(true);
  puck_.pairing = true;
  const auto sub = ctx_->Submit("devices.pair@1", R"({"usb":"fake","name":"desk"})");
  ASSERT_EQ(sub.status, MN_OK) << sub.error_json;
  EXPECT_EQ(WaitFor("pairing.sas")["colours"].size(), 4U);
  WaitFor("job.done", static_cast<std::int64_t>(sub.job));
  EXPECT_EQ(Call("devices.list@1", "{}")["devices"].size(), 1U);
  EXPECT_EQ(ctx_->Submit("devices.pair@1", "{}").status, MN_E_INVALID);
}

TEST_F(PipelineTest, BadSubmissions) {
  Open(true);
  const auto status = [&](const std::string &method, const std::string &params) {
    return ctx_->Submit(method, params).status;
  };
  EXPECT_EQ(status("sync.run@1", "not json"), MN_E_INVALID);
  EXPECT_EQ(status("sync.run@1", "[]"), MN_E_INVALID);
  EXPECT_EQ(status("sync.run@1", "{}"), MN_E_INVALID);
  EXPECT_EQ(status("sync.run@1", ""), MN_E_INVALID);
  EXPECT_EQ(status("transcribe.run@1", R"({"recording":"x"})"), MN_E_INVALID);
  EXPECT_EQ(status("recordings.list@1", "{}"), MN_E_INVALID);
  EXPECT_EQ(ctx_->Cancel(4242), MN_E_NOT_FOUND);
  // No language model: nothing to plan or redo drafts with.
  EXPECT_EQ(status("planner.plan@1", R"({"recording":1})"), MN_E_MODEL);
  EXPECT_EQ(status("planner.redraft@1", R"({"action":1,"instruction":"x"})"), MN_E_MODEL);

  // The store failing (on this thread, where Submit and Call run).
  st::Db::FailAfter(1);
  EXPECT_EQ(status("sync.run@1", R"({"usb":"fake"})"), MN_E_IO);
  st::Db::FailAfter(1);
  EXPECT_EQ(Call("jobs.get@1", R"({"id":1})")["_status"], MN_E_IO);
  st::Db::FailAfter(1);
  EXPECT_EQ(Call("jobs.list@1", "{}")["_status"], MN_E_IO);
  st::Db::FailAfter(0);
}

#if !defined(_WIN32)
// The real USB opener: a port that isn't there, and a pty that never
// answers (a puck that's plugged in but not talking).
TEST_F(PipelineTest, TheDefaultOpenerOpensSerialPorts) {
  micnote::api::ContextOptions o;
  o.now = Clock();
  o.link_timeout = std::chrono::milliseconds(20);
  auto ctx = micnote::api::Context::Open(
      dir() / "ctx", std::make_unique<micnote::secrets::FileSecrets>(dir() / "secrets"),
      &PipelineTest::OnEvent, this, std::move(o));
  ASSERT_TRUE(ctx);
  ctx_ = std::move(*ctx);

  const auto missing = ctx_->Submit("sync.run@1", R"({"usb":"/dev/micnote-nowhere"})");
  EXPECT_NE(WaitFor("job.failed", static_cast<std::int64_t>(missing.job))["error"]
                .get<std::string>()
                .find("can't open"),
            std::string::npos);

  const int master = posix_openpt(O_RDWR | O_NOCTTY);
  ASSERT_GE(master, 0);
  ASSERT_EQ(grantpt(master), 0);
  ASSERT_EQ(unlockpt(master), 0);
  const std::string pty = ptsname(master);  // NOLINT(concurrency-mt-unsafe): one thread
  const auto silent = ctx_->Submit("sync.run@1", json{{"usb", pty}}.dump());
  EXPECT_NE(
      WaitFor("job.failed", static_cast<std::int64_t>(silent.job))["error"].get<std::string>().find(
          "Hello"),
      std::string::npos);
  ctx_.reset();
  close(master);
}
#endif

TEST_F(PipelineTest, CancelAndRetry) {
  Open(false);
  // A port that doesn't open: retried later, then cancelled while queued.
  const auto sub = ctx_->Submit("sync.run@1", R"({"usb":"elsewhere"})");
  const json failed = WaitFor("job.failed", static_cast<std::int64_t>(sub.job));
  EXPECT_EQ(failed["retry_at"], jobs::RetryAt(now_, 1));
  EXPECT_EQ(ctx_->Cancel(sub.job), MN_OK);
  WaitFor("job.cancelled", static_cast<std::int64_t>(sub.job));
  EXPECT_EQ(ctx_->Cancel(sub.job), MN_E_NOT_FOUND);
  ctx_->PokeJobs();
}

}  // namespace
