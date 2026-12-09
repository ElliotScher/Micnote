// The C ABI's methods (stage 2 §4.7), through api::Context: every method,
// its results and its errors. Data goes in through a second connection to
// the same encrypted database, as the job queue will put it there.
#include "api/context.hpp"

#include <micnote.h>

#include <gtest/gtest.h>

#include <cstddef>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <random>
#include <string>
#include <vector>

#include "secrets/secrets.hpp"
#include "store/db.hpp"
#include "store/repos.hpp"
#include <nlohmann/json.hpp>

namespace {

namespace fs = std::filesystem;
namespace st = micnote::store;
using micnote::api::Context;
using micnote::secrets::FileSecrets;
using nlohmann::json;

class ContextTest : public ::testing::Test {
 public:
  ContextTest() {
    std::random_device rd;
    dir_ = fs::temp_directory_path() / ("micnote-context-test-" + std::to_string(rd()));
    auto ctx = Context::Open(dir_ / "data", std::make_unique<FileSecrets>(dir_ / "secrets"),
                             &ContextTest::OnEvent, this);
    EXPECT_TRUE(ctx) << ctx.error().message;
    ctx_ = std::move(*ctx);
  }
  ContextTest(const ContextTest &) = delete;
  ContextTest &operator=(const ContextTest &) = delete;
  ContextTest(ContextTest &&) = delete;
  ContextTest &operator=(ContextTest &&) = delete;
  ~ContextTest() override {
    ctx_.reset();
    std::error_code ec;
    fs::remove_all(dir_, ec);
  }

 protected:
  // A second connection, with the key the context stored.
  st::Db Side() {
    FileSecrets s(dir_ / "secrets");
    const auto key = s.Get("db_key").value();
    st::DbKey k{};
    std::ranges::copy(key, k.begin());
    return std::move(st::Db::Open(dir_ / "data" / "micnote.db", k).value());
  }

  struct Result {
    mn_status status;
    json body;
  };
  Result Call(const std::string &method, const std::string &params = "{}") {
    const auto r = ctx_->Call(method, params);
    return Result{.status = r.status, .body = json::parse(r.json)};
  }

  static std::int64_t SeedRecording(st::Db &db, std::int64_t rec_id) {
    st::Device d;
    d.device_id.fill(std::byte{4});
    d.name = "desk";
    d.paired_at = 10;
    const auto dev = st::UpsertDevice(db, d).value();
    st::StoredRecording r;
    r.device = dev;
    r.rec_id = rec_id;
    r.start_unix_ms = rec_id == 1 ? 0 : 1763800000000;
    r.time_confidence = rec_id == 1 ? st::TimeConfidence::kUnknown : st::TimeConfidence::kRtc;
    r.duration_ms = 5000;
    r.mnr_path = "rec/" + std::to_string(rec_id) + ".mnr";
    r.sha256 = {std::byte{0xAB}, std::byte{0x01}};
    r.created_at = 100 + rec_id;
    r.markers = {st::StoredMarker{.offset_ms = 1000, .kind = 1}};
    return st::InsertRecording(db, r).value();
  }

  mn_status CallRaw(const std::string &method, const std::string &params) {
    return ctx_->Call(method, params).status;
  }

  [[nodiscard]] const fs::path &dir() const { return dir_; }
  [[nodiscard]] std::vector<std::string> events() {
    const std::scoped_lock lock(events_mu_);
    return events_;
  }

 private:
  // Events come from the job queue's threads too.
  static void OnEvent(void *ud, const char *event_json) {
    auto *self = static_cast<ContextTest *>(ud);
    const std::scoped_lock lock(self->events_mu_);
    self->events_.emplace_back(event_json);
  }
  fs::path dir_;
  std::unique_ptr<Context> ctx_;
  std::mutex events_mu_;
  std::vector<std::string> events_;
};

TEST_F(ContextTest, RegisteringAConnector) {
  const json def = json::parse(R"({"connector":"notes","version":1,"actions":[{"type":"save_note",
      "description":"Save a note.","risk":"low","context_fetchers":[],
      "params_schema":{"type":"object","additionalProperties":false,"required":["text"],
      "properties":{"text":{"type":"string"}}}}]})");
  const auto r = Call("planner.register_connector@1", json{{"definition", def}}.dump());
  ASSERT_EQ(r.status, MN_OK) << r.body;
  EXPECT_EQ(r.body, json::parse(R"({"connector":"notes","version":1,"actions":["save_note"]})"));
  // A newer version replaces it.
  json v2 = def;
  v2["version"] = 2;
  EXPECT_EQ(Call("planner.register_connector@1", json{{"definition", v2}}.dump()).body["version"],
            2);
  for (const std::string bad :
       {"{}", R"({"definition":"x"})", R"({"definition":{}})",
        R"({"definition":{"connector":"notes","version":0,"actions":[]}})"}) {
    const auto b = Call("planner.register_connector@1", bad);
    EXPECT_EQ(b.status, MN_E_INVALID) << bad;
  }
  // Built-in connectors can be updated too, but not to an older version.
  json older = def;
  older["connector"] = "email";
  older["version"] = 0;
  EXPECT_EQ(Call("planner.register_connector@1", json{{"definition", older}}.dump()).status,
            MN_E_INVALID);
}

TEST_F(ContextTest, EmptyStore) {
  EXPECT_EQ(Call("recordings.list@1").body, json::parse(R"({"recordings":[]})"));
  EXPECT_EQ(Call("devices.list@1").body, json::parse(R"({"devices":[]})"));
}

TEST_F(ContextTest, RecordingsAndDevices) {
  st::Db db = Side();
  const auto a = SeedRecording(db, 1);
  const auto b = SeedRecording(db, 2);

  auto r = Call("recordings.list@1");
  ASSERT_EQ(r.status, MN_OK);
  ASSERT_EQ(r.body["recordings"].size(), 2U);
  EXPECT_EQ(r.body["recordings"][0]["id"], b) << "newest first";
  EXPECT_EQ(r.body["recordings"][0]["start_unix_ms"], 1763800000000);
  EXPECT_EQ(r.body["recordings"][1]["start_unix_ms"], nullptr) << "time unknown";
  EXPECT_EQ(r.body["recordings"][1]["time_confidence"], "unknown");
  EXPECT_EQ(r.body["recordings"][1]["sha256"], "ab01");
  EXPECT_EQ(Call("recordings.list@1", R"({"limit":1})").body["recordings"].size(), 1U);
  // A limit that isn't a count is ignored.
  EXPECT_EQ(Call("recordings.list@1", R"({"limit":-1})").body["recordings"].size(), 2U);
  EXPECT_EQ(Call("recordings.list@1", R"({"limit":"2"})").body["recordings"].size(), 2U);

  r = Call("recordings.get@1", "{\"id\":" + std::to_string(a) + "}");
  ASSERT_EQ(r.status, MN_OK);
  EXPECT_EQ(r.body["rec_id"], 1);
  EXPECT_EQ(r.body["markers"], json::parse(R"([{"offset_ms":1000,"kind":1}])"));
  EXPECT_EQ(r.body["state"], "synced");

  const auto devices = Call("devices.list@1").body["devices"];
  ASSERT_EQ(devices.size(), 1U);
  EXPECT_EQ(devices[0]["device_id"], "0404040404040404");
  EXPECT_EQ(devices[0]["host_slot"], nullptr);
  EXPECT_EQ(devices[0]["last_seen"], nullptr);
  ASSERT_TRUE(st::TouchDevice(db, devices[0]["id"].get<std::int64_t>(), 77, "0.1.0"));
  st::Device d;
  d.device_id.fill(std::byte{4});
  d.host_slot = 1;
  d.paired_at = 10;
  d.last_seen = 77;
  ASSERT_TRUE(st::UpsertDevice(db, d));
  const auto touched = Call("devices.list@1").body["devices"][0];
  EXPECT_EQ(touched["host_slot"], 1);
  EXPECT_EQ(touched["last_seen"], 77);
}

TEST_F(ContextTest, DeleteRemovesTheRowAndTheFile) {
  st::Db db = Side();
  const auto id = SeedRecording(db, 1);
  fs::create_directories(dir() / "data" / "rec");
  std::ofstream(dir() / "data" / "rec" / "1.mnr") << "x";

  const auto r = Call("recordings.delete@1", "{\"id\":" + std::to_string(id) + "}");
  ASSERT_EQ(r.status, MN_OK) << r.body.dump();
  EXPECT_FALSE(fs::exists(dir() / "data" / "rec" / "1.mnr"));
  EXPECT_EQ(Call("recordings.get@1", "{\"id\":" + std::to_string(id) + "}").status, MN_E_NOT_FOUND);
  ASSERT_EQ(events().size(), 1U);
  EXPECT_EQ(json::parse(events()[0])["type"], "recording.deleted");
  EXPECT_EQ(Call("recordings.delete@1", "{\"id\":" + std::to_string(id) + "}").status,
            MN_E_NOT_FOUND);
}

TEST_F(ContextTest, DeleteNeverLeavesTheDataDirectory) {
  st::Db db = Side();
  st::Device d;
  d.device_id.fill(std::byte{5});
  d.paired_at = 1;
  const auto dev = st::UpsertDevice(db, d).value();
  std::ofstream(dir() / "outside") << "keep me";
  for (const auto &path :
       {std::string("../outside"), (dir() / "outside").string(), std::string()}) {
    st::StoredRecording r;
    r.device = dev;
    r.rec_id = static_cast<std::int64_t>(path.size()) + 100;
    r.mnr_path = path;
    r.created_at = 1;
    const auto id = st::InsertRecording(db, r).value();
    EXPECT_EQ(Call("recordings.delete@1", "{\"id\":" + std::to_string(id) + "}").status, MN_OK);
  }
  EXPECT_TRUE(fs::exists(dir() / "outside"));
}

TEST_F(ContextTest, TranscriptsAndSearch) {
  st::Db db = Side();
  const auto rec = SeedRecording(db, 1);
  st::Transcript t;
  t.recording = rec;
  t.model = "small.en";
  t.backend = "cpu";
  t.language = "en";
  t.created_at = 3;
  t.rtf = 0.5;
  t.segments = {st::Segment{.start_ms = 0,
                            .end_ms = 900,
                            .text = "email Jeff about the budget",
                            .avg_logprob = -0.1,
                            .no_speech_prob = 0.0},
                // Invalid UTF-8 comes back replaced, not as an error.
                st::Segment{.start_ms = 900,
                            .end_ms = 1800,
                            .text = "bad \xff byte",
                            .avg_logprob = 0,
                            .no_speech_prob = 0}};
  ASSERT_TRUE(st::SaveTranscript(db, t));

  auto r = Call("transcripts.get@1", "{\"recording\":" + std::to_string(rec) + "}");
  ASSERT_EQ(r.status, MN_OK) << r.body.dump();
  EXPECT_EQ(r.body["model"], "small.en");
  ASSERT_EQ(r.body["segments"].size(), 2U);
  EXPECT_EQ(r.body["segments"][0]["text"], "email Jeff about the budget");
  EXPECT_EQ(r.body["segments"][1]["text"], "bad \xEF\xBF\xBD byte");
  EXPECT_EQ(Call("transcripts.get@1", R"({"recording":999})").status, MN_E_NOT_FOUND);

  r = Call("search.query@1", R"({"q":"budget"})");
  ASSERT_EQ(r.status, MN_OK);
  ASSERT_EQ(r.body["hits"].size(), 1U);
  EXPECT_EQ(r.body["hits"][0]["recording"], rec);
  EXPECT_EQ(Call("search.query@1", R"({"q":"budget","limit":0})").body["hits"].size(), 0U);
  EXPECT_EQ(Call("search.query@1", R"({"q":"\"open"})").status, MN_E_INVALID);
  EXPECT_EQ(Call("search.query@1", R"({"q":""})").status, MN_E_INVALID);
  EXPECT_EQ(Call("search.query@1", R"({"q":3})").status, MN_E_INVALID);
  EXPECT_EQ(Call("search.query@1").status, MN_E_INVALID);
}

TEST_F(ContextTest, Settings) {
  EXPECT_EQ(Call("settings.get@1", R"({"key":"vocab"})").body["value"], nullptr);
  auto r = Call("settings.set@1", R"({"key":"vocab","value":["Jeff","micnote"]})");
  ASSERT_EQ(r.status, MN_OK);
  EXPECT_EQ(Call("settings.get@1", R"({"key":"vocab"})").body["value"],
            json::parse(R"(["Jeff","micnote"])"));
  EXPECT_EQ(Call("settings.get@1", R"({"key":1})").status, MN_E_INVALID);
  EXPECT_EQ(Call("settings.get@1").status, MN_E_INVALID);
  EXPECT_EQ(Call("settings.set@1", R"({"key":"x"})").status, MN_E_INVALID);
  EXPECT_EQ(Call("settings.set@1", R"({"value":1})").status, MN_E_INVALID);
  EXPECT_EQ(Call("settings.set@1", R"({"key":2,"value":1})").status, MN_E_INVALID);
}

TEST_F(ContextTest, BadRequests) {
  auto r = Call("recordings.get@1", R"({"id":"seven"})");
  EXPECT_EQ(r.status, MN_E_INVALID);
  EXPECT_EQ(r.body["error"]["code"], "invalid_params");
  EXPECT_EQ(Call("recordings.get@1").status, MN_E_INVALID);
  EXPECT_EQ(Call("recordings.delete@1").status, MN_E_INVALID);
  EXPECT_EQ(Call("transcripts.get@1").status, MN_E_INVALID);
  EXPECT_EQ(Call("recordings.list@1", "[1]").status, MN_E_INVALID);
  EXPECT_EQ(Call("recordings.list@1", "{oops").status, MN_E_INVALID);
  r = Call("recordings.list@2");
  EXPECT_EQ(r.status, MN_E_INVALID);
  EXPECT_EQ(r.body["error"]["code"], "unknown_method");
  // Empty params mean {}.
  EXPECT_EQ(CallRaw("recordings.list@1", ""), MN_OK);
}

// A recording planned into an email still missing its body, and an action
// of a type no connector has registered.
std::int64_t SeedPlan(st::Db &db, std::int64_t recording) {
  const json email = {{"connector", "email"},
                      {"type", "send_email"},
                      {"schema_version", 1},
                      {"params", {{"to", {"jeff@example.com"}}, {"subject", "Budget"}}},
                      {"missing_fields", {"body_markdown"}}};
  EXPECT_TRUE(st::SavePlan(db, recording,
                           {{.kind = "todo",
                             .text = "email Jeff",
                             .said = "email Jeff",
                             .start_ms = 0,
                             .end_ms = 1,
                             .connector = "email",
                             .action_type = "send_email",
                             .draft_json = email.dump(),
                             .intent = "email.send_email"},
                            {.kind = "todo",
                             .text = "post it",
                             .said = "post it",
                             .start_ms = 2,
                             .end_ms = 3,
                             .connector = "slack",
                             .action_type = "post",
                             .draft_json = "{}",
                             .intent = "slack.post"}},
                           5)
                  .value());
  return st::ListActions(db, recording).value().at(0).id;
}

TEST_F(ContextTest, MovingAnAction) {
  st::Db db = Side();
  const std::int64_t id = SeedPlan(db, SeedRecording(db, 2));
  const auto move = [&](const std::string &m, int rev, const json &extra = json::object()) {
    json p = extra;
    p["action"] = id;
    p["move"] = m;
    p["rev"] = rev;
    return Call("actions.move@1", p.dump());
  };

  const json listed = Call("actions.list@1").body["actions"];
  ASSERT_EQ(listed.size(), 2U);
  EXPECT_EQ(listed[0]["risk"], "high") << "the registry's, for sending email";
  EXPECT_EQ(listed[0]["confirmed_revision"], nullptr);
  EXPECT_EQ(listed[0]["idempotency_key"].get<std::string>().size(), 32U);
  EXPECT_EQ(listed[1]["risk"], nullptr) << "no connector registered slack";
  EXPECT_EQ(listed[0]["last_run"], nullptr);

  // Bad requests.
  EXPECT_EQ(Call("actions.move@1", R"({"rev":1,"move":"edit"})").status, MN_E_INVALID);
  EXPECT_EQ(Call("actions.move@1", R"({"action":1,"move":"edit"})").status, MN_E_INVALID);
  EXPECT_EQ(move("leap", 1).status, MN_E_INVALID);
  EXPECT_EQ(Call("actions.move@1", R"({"action":1,"rev":1,"move":3})").status, MN_E_INVALID);
  EXPECT_EQ(Call("actions.move@1", R"({"action":99,"rev":1,"move":"edit"})").status,
            MN_E_NOT_FOUND);
  EXPECT_EQ(move("edit", 1).status, MN_E_INVALID) << "no draft";
  EXPECT_EQ(move("edit", 1, {{"draft", {{"connector", "github"}, {"type", "send_email"}}}}).status,
            MN_E_INVALID)
      << "another kind of action";
  EXPECT_EQ(move("succeed", 1, {{"result", "x"}}).status, MN_E_INVALID);
  EXPECT_EQ(move("fail", 1, {{"error", 3}}).status, MN_E_INVALID);

  // Unfinished: it can't be confirmed.
  auto r = move("confirm", 1);
  EXPECT_EQ(r.status, MN_E_INVALID);
  EXPECT_EQ(r.body["error"]["code"], "invalid_draft");
  EXPECT_TRUE(r.body["error"]["message"].get<std::string>().contains("/body_markdown"))
      << r.body.dump();

  // Finished by the user, then confirmed, run and undone.
  const json done = {{"connector", "email"},
                     {"type", "send_email"},
                     {"schema_version", 1},
                     {"params",
                      {{"to", {"jeff@example.com"}},
                       {"subject", "Budget"},
                       {"body_markdown", "The numbers are in."}}}};
  r = move("edit", 1, {{"draft", done}});
  ASSERT_EQ(r.status, MN_OK) << r.body.dump();
  EXPECT_EQ(r.body["state"], "editing");
  EXPECT_EQ(r.body["revision"], 2);
  EXPECT_EQ(r.body["author"], "user");
  EXPECT_EQ(r.body["execution"], nullptr);
  r = move("confirm", 1);
  EXPECT_EQ(r.body["error"]["code"], "stale_revision");
  r = move("confirm", 2);
  ASSERT_EQ(r.status, MN_OK) << r.body.dump();
  EXPECT_EQ(r.body["from"], "editing");
  EXPECT_EQ(r.body["to"], "confirming");
  EXPECT_EQ(r.body["confirmed_revision"], 2);
  r = move("start", 2);
  ASSERT_EQ(r.status, MN_OK);
  EXPECT_TRUE(r.body["execution"].is_number());
  EXPECT_EQ(r.body["last_run"]["outcome"], nullptr) << "running";
  r = move("succeed", 2, {{"result", {{"message_id", "<m1@micnote>"}}}});
  ASSERT_EQ(r.status, MN_OK);
  EXPECT_EQ(r.body["last_run"]["outcome"], "done");
  EXPECT_EQ(r.body["last_run"]["result"]["message_id"], "<m1@micnote>");
  EXPECT_EQ(r.body["last_run"]["rev"], 2);
  EXPECT_EQ(r.body["last_run"]["error"], nullptr);
  EXPECT_EQ(Call("actions.list@1").body["actions"][0]["last_run"]["outcome"], "done");
  ASSERT_EQ(move("undo", 2).status, MN_OK);
  r = move("discard", 2);
  EXPECT_EQ(r.body["error"]["code"], "not_allowed");
  EXPECT_TRUE(r.body["error"]["message"].get<std::string>().contains("undone"));
  bool changed = false;
  for (const auto &e : events()) {
    const json ev = json::parse(e);
    changed = changed || (ev["type"] == "action.changed" && ev["action"] == id &&
                          ev["state"] == "confirming" && ev["revision"] == 2);
  }
  EXPECT_TRUE(changed);
}

// A review drafted on a pull request that later moved: the app re-anchors
// it, replaces the pull request kept with the item, and confirm checks the
// comments against the new diff (stage 4 PR 5).
TEST_F(ContextTest, AnItemsPullRequestCanBeReplaced) {
  st::Db db = Side();
  const std::int64_t rec = SeedRecording(db, 7);
  const auto pr = [](const std::string &patch) {
    return json{{"repo", "a/b"},
                {"number", 3},
                {"head_sha", "abc"},
                {"files", {{{"path", "x.cpp"}, {"patch", patch}}}}};
  };
  const json review = {
      {"connector", "github"},
      {"type", "review_pr"},
      {"schema_version", 1},
      {"params",
       {{"repo", "a/b"},
        {"number", 3},
        {"verdict", "COMMENT"},
        {"summary_markdown", "One thing."},
        {"comments",
         {{{"path", "x.cpp"}, {"line", 5}, {"side", "RIGHT"}, {"body_markdown", "Why?"}}}}}}};
  ASSERT_TRUE(st::SavePlan(db, rec,
                           {{.kind = "todo",
                             .text = "review PR 3",
                             .said = "review PR 3 on b",
                             .start_ms = 0,
                             .end_ms = 1,
                             .connector = "github",
                             .action_type = "review_pr",
                             .draft_json = review.dump(),
                             .intent = "github.review_pr",
                             .context_json = json{{"pr", pr("@@ -1,1 +1,2 @@\n a\n+b")}}.dump()}},
                           5)
                  .value());
  const json items = Call("items.list@1", json{{"recording", rec}}.dump()).body["items"];
  ASSERT_EQ(items.size(), 1U);
  EXPECT_EQ(items[0]["context"]["pr"]["head_sha"], "abc") << "the app sees what was looked up";
  const std::int64_t item = items[0]["id"];
  const std::int64_t action = st::ListActions(db, rec).value().at(0).id;
  const auto confirm = [&] {
    return Call("actions.move@1", json{{"action", action}, {"move", "confirm"}, {"rev", 1}}.dump());
  };
  EXPECT_EQ(confirm().status, MN_E_INVALID) << "line 5 isn't in the old diff";

  auto r = Call("items.set_context@1",
                json{{"item", item}, {"pr", pr("@@ -1,1 +1,5 @@\n a\n+b\n+c\n+d\n+e")}}.dump());
  ASSERT_EQ(r.status, MN_OK) << r.body;
  EXPECT_EQ(r.body["context"]["pr"]["files"][0]["path"], "x.cpp");
  EXPECT_EQ(confirm().status, MN_OK) << "it is in the new one";

  // Bad requests.
  EXPECT_EQ(Call("items.set_context@1", R"({"pr":{}})").status, MN_E_INVALID);
  EXPECT_EQ(Call("items.set_context@1", json{{"item", item}}.dump()).status, MN_E_INVALID);
  EXPECT_EQ(Call("items.set_context@1", json{{"item", item}, {"pr", 1}}.dump()).status,
            MN_E_INVALID);
  EXPECT_EQ(Call("items.set_context@1", R"({"item":999,"pr":{}})").status, MN_E_NOT_FOUND);
  // A context that isn't an object (never written so) is started afresh.
  ASSERT_TRUE(db.Exec("UPDATE items SET context_json = 'x'"));
  EXPECT_EQ(Call("items.list@1", json{{"recording", rec}}.dump()).body["items"][0]["context"],
            json::object());
  r = Call("items.set_context@1", json{{"item", item}, {"pr", {{"number", 3}}}}.dump());
  EXPECT_EQ(r.body["context"], json({{"pr", {{"number", 3}}}}));
  // The store failing at each of its calls.
  for (int n = 1;; ++n) {
    st::Db::FailAfter(n);
    r = Call("items.set_context@1", json{{"item", item}, {"pr", json::object()}}.dump());
    const bool pending = st::Db::FaultPending();
    st::Db::FailAfter(0);
    if (pending) {
      EXPECT_EQ(r.status, MN_OK);
      break;
    }
    EXPECT_EQ(r.status, MN_E_IO) << n;
  }
}

TEST_F(ContextTest, StoreErrorsAreReportedNotThrown) {
  // Every method that reads the store, with its first database call failing.
  for (const char *m : {"devices.list@1", "recordings.list@1", "settings.get@1", "settings.set@1",
                        "search.query@1"}) {
    st::Db::FailAfter(1);
    const auto r = Call(m, R"({"key":"k","value":1,"q":"x","id":1,"recording":1})");
    st::Db::FailAfter(0);
    EXPECT_NE(r.status, MN_OK) << m;
    EXPECT_TRUE(r.body.contains("error")) << m;
  }
  for (const char *m : {
           "recordings.get@1",
           "recordings.delete@1",
           "transcripts.get@1",
           "items.list@1",
           "actions.list@1",
           "actions.get@1",
#if defined(MICNOTE_HAVE_CLOUD)
           "planner.cloud_preview@1",
#endif
       }) {
    st::Db::FailAfter(1);
    EXPECT_EQ(Call(m, R"({"id":1,"recording":1,"item":1})").status, MN_E_IO) << m;
    st::Db::FailAfter(0);
  }
  // Moving, listing and getting actions failing at each of their database
  // calls, each time on a fresh action (a move that committed before the
  // failure has moved it on).
  {
    st::Db side = Side();
    std::int64_t rec = 1000;  // clear of the delete sweep's recordings below
    for (const char *m : {"confirm", "discard", "list", "get"}) {
      for (int n = 1; n < 30; ++n) {
        const std::int64_t row = SeedRecording(side, ++rec);
        const std::int64_t id = SeedPlan(side, row);
        const std::string mv = m;
        st::Db::FailAfter(n);
        Result r{.status = MN_OK, .body = {}};
        if (mv == "list") {
          r = Call("actions.list@1", json{{"recording", row}}.dump());
        } else if (mv == "get") {
          r = Call("actions.get@1", json{{"id", id}}.dump());
        } else {
          r = Call("actions.move@1", json{{"action", id}, {"rev", 1}, {"move", m}}.dump());
        }
        const bool untouched = st::Db::FaultPending();
        st::Db::FailAfter(0);
        if (untouched) {
          break;
        }
        EXPECT_NE(r.status, MN_OK) << m << " " << n;
      }
    }
  }
  // Delete failing at each of its database calls after the lookup.
  st::Db db = Side();
  bool deleted = false;
  for (int n = 1; n < 30 && !deleted; ++n) {
    const auto id = SeedRecording(db, 100 + n);
    st::Db::FailAfter(n);
    const auto r = Call("recordings.delete@1", "{\"id\":" + std::to_string(id) + "}");
    deleted = !st::Db::FaultPending() && r.status == MN_OK;
    const bool untouched = st::Db::FaultPending();
    st::Db::FailAfter(0);
    if (untouched) {
      EXPECT_EQ(r.status, MN_OK);
      break;
    }
    EXPECT_TRUE(r.status == MN_E_IO || r.status == MN_OK) << n;
  }
}

TEST_F(ContextTest, ACorruptSettingIsAnInternalErrorNotACrash) {
  st::Db db = Side();
  ASSERT_TRUE(st::SetSetting(db, "broken", "{not json"));
  const auto r = Call("settings.get@1", R"({"key":"broken"})");
  EXPECT_EQ(r.status, MN_E_INTERNAL);
  EXPECT_EQ(r.body["error"]["code"], "internal");
}

TEST(ContextOpen, Failures) {
  std::random_device rd;
  const fs::path dir = fs::temp_directory_path() / ("micnote-context-open-" + std::to_string(rd()));
  fs::create_directories(dir);
  std::ofstream(dir / "file") << "x";

  // data_dir is a file.
  auto r = Context::Open(dir / "file", std::make_unique<FileSecrets>(dir / "s"), nullptr, nullptr);
  ASSERT_FALSE(r);
  EXPECT_EQ(r.error().status, MN_E_IO);

  // The secret store can't hold db_key.
  r = Context::Open(dir / "d1", std::make_unique<FileSecrets>(dir / "file"), nullptr, nullptr);
  ASSERT_FALSE(r);
  EXPECT_EQ(r.error().status, MN_E_CRYPTO);

  // micnote.db isn't a database at all, or is from a newer build.
  fs::create_directories(dir / "d2" / "micnote.db");
  r = Context::Open(dir / "d2", std::make_unique<FileSecrets>(dir / "s2"), nullptr, nullptr);
  ASSERT_FALSE(r);
  EXPECT_EQ(r.error().status, MN_E_IO);

  {
    auto ok =
        Context::Open(dir / "d3", std::make_unique<FileSecrets>(dir / "s3"), nullptr, nullptr);
    ASSERT_TRUE(ok);
  }
  {
    FileSecrets s(dir / "s3");
    st::DbKey k{};
    std::ranges::copy(s.Get("db_key").value(), k.begin());
    auto db = st::Db::Open(dir / "d3" / "micnote.db", k);
    ASSERT_TRUE(db->Exec("PRAGMA user_version = 99;"));
  }
  r = Context::Open(dir / "d3", std::make_unique<FileSecrets>(dir / "s3"), nullptr, nullptr);
  ASSERT_FALSE(r);
  EXPECT_EQ(r.error().code, "store");

  // The C config without its required parts.
  const mn_config empty{};
  EXPECT_EQ(Context::Open(empty).error().status, MN_E_INVALID);
  const std::string d = (dir / "d4").string();
  const auto open = [&](const mn_secret *secrets, std::size_t n, mn_event_fn on_event = nullptr,
                        void *ud = nullptr, std::uint32_t flags = 0) {
    return Context::Open(mn_config{.data_dir = d.c_str(),
                                   .models_dir = nullptr,
                                   .secrets = secrets,
                                   .secret_count = n,
                                   .on_event = on_event,
                                   .user_data = ud,
                                   .flags = flags});
  };
  EXPECT_EQ(open(nullptr, 1).error().status, MN_E_INVALID);
  EXPECT_EQ(open(nullptr, 0).error().code, "no_db_key") << "the host must make it";
  std::array<std::uint8_t, 32> key{};
  key.fill(7);
  std::array<mn_secret, 2> list = {mn_secret{.name = "db_key", .data = key.data(), .len = 16},
                                   mn_secret{.name = "x", .data = nullptr, .len = 0}};
  EXPECT_EQ(open(list.data(), 2).error().code, "no_db_key") << "16 bytes isn't a db_key";
  list[0].len = 32;
  list[1].len = 3;
  EXPECT_EQ(open(list.data(), 2).error().status, MN_E_INVALID) << "no data for 3 bytes";
  list[1] = mn_secret{.name = "../x", .data = key.data(), .len = 1};
  EXPECT_EQ(open(list.data(), 2).error().status, MN_E_INVALID);
  list[1] = mn_secret{.name = nullptr, .data = key.data(), .len = 1};
  EXPECT_EQ(open(list.data(), 2).error().status, MN_E_INVALID);
  // Opened: secrets are read back, and a change is reported by name only.
  list[1] = mn_secret{.name = "host.key", .data = key.data(), .len = 2};
  std::vector<std::string> events;
  const auto record = [](void *ud, const char *e) {
    static_cast<std::vector<std::string> *>(ud)->emplace_back(e);
  };
  {
    auto ctx = open(list.data(), 2, record, &events);
    ASSERT_TRUE(ctx) << ctx.error().message;
    const auto got = (*ctx)->Call("secrets.get@1", R"({"name":"host.key"})");
    EXPECT_EQ(json::parse(got.json), json::parse(R"({"name":"host.key","value":"Bwc="})"));
    for (const auto &[bytes, b64] : std::vector<std::pair<std::size_t, std::string>>{
             {1, "Bw=="}, {3, "BwcH"}, {4, "BwcHBw=="}}) {
      ASSERT_TRUE((*ctx)->secrets().Set("k", std::as_bytes(std::span(key.data(), bytes))));
      EXPECT_EQ(json::parse((*ctx)->Call("secrets.get@1", R"({"name":"k"})").json)["value"], b64);
    }
    EXPECT_EQ(events.back(), R"({"names":["k"],"type":"secrets.changed"})");
    EXPECT_FALSE(events.back().contains("Bw")) << "never the value";
    ASSERT_TRUE((*ctx)->secrets().Remove("k"));
    EXPECT_EQ(json::parse((*ctx)->Call("secrets.get@1", R"({"name":"k"})").json)["value"], nullptr);
    EXPECT_EQ((*ctx)->Call("secrets.get@1", R"({"name":".."})").status, MN_E_INVALID);
    EXPECT_EQ((*ctx)->Call("secrets.get@1", "{}").status, MN_E_INVALID);
  }
  // Owned events: copies for the host to free (as a Dart listener needs).
  {
    std::vector<std::string> owned;
    const auto take = [](void *ud, const char *e) {
      static_cast<std::vector<std::string> *>(ud)->emplace_back(e);
      std::free(const_cast<char *>(e));  // NOLINT: what mn_free does
    };
    auto ctx = open(list.data(), 2, take, &owned, MN_EVENTS_OWNED);
    ASSERT_TRUE(ctx);
    ASSERT_TRUE((*ctx)->secrets().Set("k", std::as_bytes(std::span(key.data(), 1))));
    (*ctx)->Emit(R"({"type":"x"})");
    ASSERT_GE(owned.size(), 2U);
    EXPECT_EQ(owned.back(), R"({"type":"x"})");
    EXPECT_TRUE(owned[owned.size() - 2].contains("secrets.changed"));
  }
  {
    auto silent = open(list.data(), 2);  // no event callback: changes still apply
    ASSERT_TRUE(silent);
    ASSERT_TRUE((*silent)->secrets().Set("k", std::as_bytes(std::span(key.data(), 1))));
  }

  // No event callback: events are dropped.
  {
    auto quiet =
        Context::Open(dir / "d5", std::make_unique<FileSecrets>(dir / "s5"), nullptr, nullptr);
    ASSERT_TRUE(quiet);
    (*quiet)->Emit(R"({"type":"nobody.listens"})");
    // A store that can't read a secret (too big to be one).
    std::ofstream(dir / "s5" / "huge") << std::string(5000, 'x');
    EXPECT_EQ((*quiet)->Call("secrets.get@1", R"({"name":"huge"})").status, MN_E_CRYPTO);
  }
  std::error_code ec;
  fs::remove_all(dir, ec);
}

// --- models.list@1, models.select@1 ------------------------------------------

class ModelsContext : public ::testing::Test {
 public:
  ModelsContext() {
    std::random_device rd;
    dir_ = fs::temp_directory_path() / ("micnote-models-ctx-" + std::to_string(rd()));
  }
  ModelsContext(const ModelsContext &) = delete;
  ModelsContext &operator=(const ModelsContext &) = delete;
  ModelsContext(ModelsContext &&) = delete;
  ModelsContext &operator=(ModelsContext &&) = delete;
  ~ModelsContext() override {
    ctx_.reset();
    std::error_code ec;
    fs::remove_all(dir_, ec);
  }

 protected:
  void Open(micnote::models::Device device, std::string manifest = "") {
    ctx_.reset();
    micnote::api::ContextOptions o;
    o.models_dir = dir_ / "models";
    o.manifest_json = std::move(manifest);
    o.device = device;
    auto ctx = Context::Open(dir_ / "data", std::make_unique<FileSecrets>(dir_ / "secrets"),
                             nullptr, nullptr, std::move(o));
    ASSERT_TRUE(ctx) << ctx.error().message;
    ctx_ = std::move(*ctx);
  }
  json Ok(const std::string &method, const std::string &params = "{}") {
    const auto r = ctx_->Call(method, params);
    EXPECT_EQ(r.status, MN_OK) << method << " " << params << ": " << r.json;
    return json::parse(r.json);
  }
  mn_status Status(const std::string &method, const std::string &params) {
    return ctx_->Call(method, params).status;
  }
  static const json &ById(const json &list, const std::string &id) {
    for (const auto &m : list["models"]) {
      if (m["id"] == id) {
        return m;
      }
    }
    static const json kNone;
    return kNone;
  }
  [[nodiscard]] const fs::path &dir() const { return dir_; }

 private:
  fs::path dir_;
  std::unique_ptr<Context> ctx_;
};

constexpr micnote::models::Device kBigDesktop{
    .cls = micnote::models::DeviceClass::kDesktop, .ram_mb = 16384, .gpu = true};
constexpr micnote::models::Device kPhone{
    .cls = micnote::models::DeviceClass::kMobile, .ram_mb = 5800, .gpu = false};

TEST_F(ModelsContext, ListsTheBuiltInModelsWithTheDefaults) {
  Open(kBigDesktop);
  const json l = Ok("models.list@1");
  EXPECT_EQ(l["device"]["class"], "desktop");
  EXPECT_EQ(l["device"]["ram_mb"], 16384);
  EXPECT_EQ(l["models_dir"], (dir() / "models").string());
  EXPECT_EQ(l["chosen"]["asr"], "whisper-large-v3-turbo-q5_0");
  EXPECT_EQ(l["chosen"]["vad"], "silero-v6.2.0");
  EXPECT_EQ(l["chosen"]["llm"], "qwen3.5-9b-q4_k_m");
  ASSERT_EQ(l["models"].size(), 7U);
  const json &turbo = ById(l, "whisper-large-v3-turbo-q5_0");
  EXPECT_EQ(turbo["kind"], "asr");
  EXPECT_EQ(turbo["file"], "ggml-large-v3-turbo-q5_0.bin");
  EXPECT_EQ(turbo["sha256"], "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2");
  EXPECT_EQ(turbo["classes"], json::array({"desktop"}));
  EXPECT_EQ(turbo["state"], "missing");
  EXPECT_EQ(turbo["default"], true);
  EXPECT_EQ(turbo["chosen"], true);
  EXPECT_EQ(ById(l, "whisper-small.en-q5_1")["default"], false);

  Open(kPhone);
  EXPECT_EQ(Ok("models.list@1")["chosen"]["asr"], "whisper-base.en-q5_1");
}

TEST_F(ModelsContext, StatesComeFromTheFiles) {
  const std::string sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
  Open(kBigDesktop,
       R"({"version":1,"models":[
         {"id":"a","kind":"asr","url":"https://x/a.bin","sha256":")" +
           sha + R"(","bytes":3,"classes":["desktop"]},
         {"id":"b","kind":"asr","url":"https://x/b.bin","sha256":")" +
           sha + R"(","bytes":3,"classes":["desktop"]}]})");
  fs::create_directories(dir() / "models");
  std::ofstream(dir() / "models" / "a.bin") << "abc";
  std::ofstream(dir() / "models" / "b.bin") << "abcdef";
  const json l = Ok("models.list@1");
  EXPECT_EQ(ById(l, "a")["state"], "present");
  EXPECT_EQ(ById(l, "b")["state"], "wrong_size");
  EXPECT_EQ(l["chosen"]["asr"], nullptr) << "this manifest has no defaults";
}

TEST_F(ModelsContext, SelectOverridesTheDefaultUntilCleared) {
  Open(kBigDesktop);
  json r = Ok("models.select@1", R"({"kind":"asr","id":"whisper-small.en-q5_1"})");
  EXPECT_EQ(r["chosen"], "whisper-small.en-q5_1");
  json l = Ok("models.list@1");
  EXPECT_EQ(l["chosen"]["asr"], "whisper-small.en-q5_1");
  EXPECT_EQ(ById(l, "whisper-small.en-q5_1")["chosen"], true);
  EXPECT_EQ(ById(l, "whisper-large-v3-turbo-q5_0")["chosen"], false);
  EXPECT_EQ(ById(l, "whisper-large-v3-turbo-q5_0")["default"], true);
  // It's a setting, so it survives a restart.
  Open(kBigDesktop);
  EXPECT_EQ(Ok("models.list@1")["chosen"]["asr"], "whisper-small.en-q5_1");

  r = Ok("models.select@1", R"({"kind":"asr","id":null})");
  EXPECT_EQ(r["chosen"], "whisper-large-v3-turbo-q5_0");
  EXPECT_EQ(Ok("models.list@1")["chosen"]["asr"], "whisper-large-v3-turbo-q5_0");
}

TEST_F(ModelsContext, SelectRefusesWhatDoesntFit) {
  Open(kPhone);
  EXPECT_EQ(Status("models.select@1", R"({"kind":"asr","id":"nope"})"), MN_E_NOT_FOUND);
  EXPECT_EQ(Status("models.select@1", R"({"kind":"vad","id":"whisper-base.en-q5_1"})"),
            MN_E_INVALID)
      << "wrong kind";
  EXPECT_EQ(Status("models.select@1", R"({"kind":"asr","id":"whisper-large-v3-turbo-q5_0"})"),
            MN_E_INVALID)
      << "a desktop model on a phone";
  for (const char *bad : {R"({})", R"({"kind":"asr"})", R"({"kind":"tts","id":null})",
                          R"({"kind":7,"id":null})", R"({"kind":"asr","id":5})"}) {
    EXPECT_EQ(Status("models.select@1", bad), MN_E_INVALID) << bad;
  }
}

// A stored choice the registry no longer offers (a newer manifest dropped
// it, or someone wrote the setting by hand) falls back to the default.
TEST_F(ModelsContext, AStaleChoiceFallsBackToTheDefault) {
  Open(kBigDesktop);
  for (const char *stale : {R"("gone")", "5", R"("silero-v6.2.0")"}) {
    Ok("settings.set@1", std::string(R"({"key":"models.asr","value":)") + stale + "}");
    EXPECT_EQ(Ok("models.list@1")["chosen"]["asr"], "whisper-large-v3-turbo-q5_0") << stale;
  }
}

TEST_F(ModelsContext, StoreErrorsAreReported) {
  Open(kBigDesktop);
  st::Db::FailAfter(1);
  EXPECT_EQ(Status("models.list@1", "{}"), MN_E_IO);
  st::Db::FailAfter(0);
  st::Db::FailAfter(1);
  EXPECT_EQ(Status("models.select@1", R"({"kind":"asr","id":null})"), MN_E_IO);
  st::Db::FailAfter(0);
}

TEST(ContextOpen, ABadManifestIsRefused) {
  std::random_device rd;
  const fs::path dir =
      fs::temp_directory_path() / ("micnote-context-manifest-" + std::to_string(rd()));
  micnote::api::ContextOptions o;
  o.manifest_json = "{";
  auto r = Context::Open(dir / "d", std::make_unique<FileSecrets>(dir / "s"), nullptr, nullptr,
                         std::move(o));
  ASSERT_FALSE(r);
  EXPECT_EQ(r.error().status, MN_E_INVALID);
  EXPECT_EQ(r.error().code, "manifest");
  std::error_code ec;
  fs::remove_all(dir, ec);
}

}  // namespace
