#include "api/context.hpp"

#include <array>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <fstream>
#include <functional>
#include <iterator>
#include <map>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

#include "actions/lifecycle.hpp"
#include "crypto/psa.hpp"
#include "planner/action_validator.hpp"
#include "planner/diff.hpp"
#include "recording/ogg_writer.hpp"
#include "recording/reader.hpp"
#include "secrets/secrets.hpp"
#include "store/repos.hpp"
#include "store/schema.hpp"
#include "transport/usb_serial.hpp"
#include <nlohmann/json.hpp>

namespace micnote::api {

namespace {

using nlohmann::json;
namespace fs = std::filesystem;

// GCOVR_EXCL_BR_START: the error makers and JSON builders below run in
// context_test; their uncovered branches are gcc's exception cleanup for the
// string and nlohmann::json temporaries.
// One event to the host: a malloc'd copy for it to free with mn_free when it
// asked to own them, else a pointer valid during the call.
void Deliver(mn_event_fn on_event, void *user_data, bool owned, const std::string &event) {
  if (on_event == nullptr) {
    return;
  }
  if (!owned) {
    on_event(user_data, event.c_str());
    return;
  }
  auto *copy =
      static_cast<char *>(std::malloc(event.size() + 1));  // NOLINT(cppcoreguidelines-no-malloc)
  if (copy == nullptr) {  // GCOVR_EXCL_BR_LINE: malloc failing can't be arranged in a test
    return;               // GCOVR_EXCL_LINE
  }
  std::memcpy(copy, event.c_str(), event.size() + 1);
  on_event(user_data, copy);
}

std::int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

ApiError Invalid(std::string message) {
  return ApiError{.status = MN_E_INVALID, .code = "invalid_params", .message = std::move(message)};
}

ApiError FromDb(const store::DbError &e) {
  return ApiError{.status = MN_E_IO, .code = "store", .message = e.message};
}

ApiError NotFound(std::string what) {
  return ApiError{.status = MN_E_NOT_FOUND, .code = "not_found", .message = std::move(what)};
}
// GCOVR_EXCL_BR_STOP

std::string Hex(std::span<const std::byte> b) {
  constexpr std::string_view kDigits = "0123456789abcdef";
  std::string s;
  for (const std::byte x : b) {
    s += kDigits.at(std::to_integer<unsigned>(x) >> 4U);
    s += kDigits.at(std::to_integer<unsigned>(x) & 0xFU);
  }
  return s;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup of `s`

// A required integer parameter.
std::expected<std::int64_t, ApiError> IntParam(const json &p, const char *name) {
  const auto it = p.find(name);
  if (it == p.end() || !it->is_number_integer()) {
    return std::unexpected(Invalid(std::string("\"") + name + "\" must be an integer"));
  }
  return it->get<std::int64_t>();
}

std::size_t LimitParam(const json &p, std::size_t fallback) {
  const auto it = p.find("limit");
  return it != p.end() && it->is_number_unsigned() ? it->get<std::size_t>() : fallback;
}

// GCOVR_EXCL_BR_START: as above.
json DeviceJson(const store::Device &d) {
  return json{{"id", d.id},
              {"device_id", Hex(d.device_id)},
              {"name", d.name},
              {"host_slot", d.host_slot ? json(*d.host_slot) : json(nullptr)},
              {"paired_at", d.paired_at},
              {"fw_version", d.fw_version},
              {"last_seen", d.last_seen ? json(*d.last_seen) : json(nullptr)}};
}

json RecordingJson(const store::StoredRecording &r) {
  json markers = json::array();
  for (const auto &m : r.markers) {
    markers.push_back({{"offset_ms", m.offset_ms}, {"kind", m.kind}});
  }
  // The start to show: the RTC's, the repaired one, or none.
  const std::int64_t start = r.start_unix_ms_fixed.value_or(r.start_unix_ms);
  return json{{"id", r.id},
              {"device", r.device},
              {"rec_id", r.rec_id},
              {"start_unix_ms", start != 0 ? json(start) : json(nullptr)},
              {"time_confidence", store::ToString(r.time_confidence)},  // GCOVR_EXCL_LINE: cleanup
              {"start_boot", r.start_boot},
              {"start_uptime_ms", r.start_uptime_ms},
              {"duration_ms", r.duration_ms},
              {"state", store::ToString(r.state)},  // GCOVR_EXCL_LINE: cleanup
              {"sha256", Hex(r.sha256)},
              {"created_at", r.created_at},
              {"markers", markers}};
}
// GCOVR_EXCL_BR_STOP

using Handler = std::function<std::expected<json, ApiError>(Context &, store::Db &, const json &)>;

// GCOVR_EXCL_BR_START: from here to Methods(), nearly every line builds
// nlohmann::json or ApiError temporaries, and what branch coverage reports
// uncovered is gcc's exception cleanup for them. The handlers' own decisions
// (missing or invalid params, not found, store errors, a corrupt setting)
// each have a test in context_test.cpp, and line coverage still applies.

std::expected<json, ApiError> DevicesList(Context & /*ctx*/, store::Db &db,
                                          const json & /*params*/) {
  auto devices = store::ListDevices(db);
  if (!devices) {
    return std::unexpected(FromDb(devices.error()));
  }
  json out = json::array();
  for (const auto &d : *devices) {
    out.push_back(DeviceJson(d));
  }
  return json{{"devices", out}};
}

std::expected<json, ApiError> RecordingsList(Context & /*ctx*/, store::Db &db, const json &p) {
  auto list = store::ListRecordings(db, LimitParam(p, 0));
  if (!list) {
    return std::unexpected(FromDb(list.error()));
  }
  json out = json::array();
  for (const auto &r : *list) {
    out.push_back(RecordingJson(r));
  }
  return json{{"recordings", out}};
}

std::expected<json, ApiError> RecordingsGet(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto id = IntParam(p, "id");
  if (!id) {
    return std::unexpected(id.error());
  }
  auto r = store::GetRecording(db, *id);
  if (!r) {
    return std::unexpected(FromDb(r.error()));
  }
  if (!r->has_value()) {
    return std::unexpected(NotFound("no recording " + std::to_string(*id)));
  }
  return RecordingJson(**r);
}

std::expected<json, ApiError> RecordingsDelete(Context &ctx, store::Db &db, const json &p) {
  const auto id = IntParam(p, "id");
  if (!id) {
    return std::unexpected(id.error());
  }
  auto r = store::GetRecording(db, *id);
  if (!r) {
    return std::unexpected(FromDb(r.error()));
  }
  if (!r->has_value()) {
    return std::unexpected(NotFound("no recording " + std::to_string(*id)));
  }
  if (auto gone = store::DeleteRecording(db, *id); !gone) {
    return std::unexpected(FromDb(gone.error()));
  }
  // Only ever a file inside data_dir (the store writes relative paths). No
  // root at all: on Windows "/x" is "relative" yet means the drive's root.
  const fs::path rel((*r)->mnr_path);
  if (!rel.empty() && !rel.has_root_path() && !(*r)->mnr_path.contains("..")) {
    std::error_code ec;
    fs::remove(ctx.data_dir() / rel, ec);
  }
  ctx.Emit(json{{"type", "recording.deleted"}, {"id", *id}}.dump());
  return json{{"deleted", *id}};
}

// Playback (stage 4 §8: a temporary file). The recording, decrypted and
// wrapped as Ogg Opus, in data_dir/playback/; one at a time, so asking for
// another deletes the last, and the folder is emptied when the core opens
// and closes. The app plays the file and may delete it when it's done.
std::expected<json, ApiError> RecordingsAudio(Context &ctx, store::Db &db, const json &p) {
  const auto id = IntParam(p, "recording");
  if (!id) {
    return std::unexpected(id.error());
  }
  auto r = store::GetRecording(db, *id);
  if (!r) {
    return std::unexpected(FromDb(r.error()));
  }
  if (!r->has_value()) {
    return std::unexpected(NotFound("no recording " + std::to_string(*id)));
  }
  const std::string &rel = (*r)->mnr_path;
  // As in RecordingsDelete: no root, no "..", so only inside data_dir.
  if (rel.empty() || fs::path(rel).has_root_path() || rel.contains("..")) {
    return std::unexpected(NotFound("recording " + std::to_string(*id) + " has no audio file"));
  }
  std::ifstream in(ctx.data_dir() / rel, std::ios::binary);
  if (!in) {
    return std::unexpected(
        ApiError{.status = MN_E_IO, .code = "io", .message = "can't read " + rel});
  }
  const std::vector<char> chars{std::istreambuf_iterator<char>(in), {}};
  std::vector<std::byte> file(chars.size());
  std::ranges::transform(chars, file.begin(), [](char c) { return static_cast<std::byte>(c); });

  auto priv = ctx.secrets().Get(secrets::kHostKey);
  if (!priv || priv->size() != crypto::kX25519KeySize) {
    return std::unexpected(
        ApiError{.status = MN_E_CRYPTO, .code = "no_host_key", .message = "no host key"});
  }
  auto host = recording::HostKey::FromPrivate(std::span(*priv).first<crypto::kX25519KeySize>());
  crypto::Wipe(*priv);
  // GCOVR_EXCL_START: any 32 bytes are an X25519 private key (it's clamped).
  if (!host) {
    return std::unexpected(
        ApiError{.status = MN_E_CRYPTO, .code = "no_host_key", .message = "bad host key"});
  }
  // GCOVR_EXCL_STOP
  const auto read = recording::ReadRecording(file, *host);
  if (!read) {
    return std::unexpected(
        ApiError{.status = MN_E_CRYPTO, .code = "decrypt", .message = "can't decrypt " + rel});
  }
  const auto ogg = recording::WriteOggOpus(*read);
  // GCOVR_EXCL_START: the packets are authenticated and came from the puck's
  // own encoder; WriteOggOpus rejecting bad ones is covered in ogg_writer_test.
  if (!ogg) {
    return std::unexpected(ApiError{
        .status = MN_E_IO, .code = "audio", .message = "the audio isn't Opus this host can wrap"});
  }
  // GCOVR_EXCL_STOP
  const fs::path dir = ctx.data_dir() / "playback";
  std::error_code ec;
  fs::remove_all(dir, ec);
  fs::create_directories(dir, ec);
  const fs::path out = dir / (std::to_string(*id) + ".opus");
  std::ofstream o(out, std::ios::binary | std::ios::trunc);
  o.write(reinterpret_cast<const char *>(ogg->data()), static_cast<std::streamsize>(ogg->size()));
  o.close();
  if (!o) {
    return std::unexpected(
        ApiError{.status = MN_E_IO, .code = "io", .message = "can't write " + out.string()});
  }
  return json{{"path", out.string()}, {"duration_ms", read->DurationMs()}};
}

std::expected<json, ApiError> TranscriptsGet(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto rec = IntParam(p, "recording");
  if (!rec) {
    return std::unexpected(rec.error());
  }
  auto t = store::GetTranscript(db, *rec);
  if (!t) {
    return std::unexpected(FromDb(t.error()));
  }
  if (!t->has_value()) {
    return std::unexpected(NotFound("no transcript for recording " + std::to_string(*rec)));
  }
  const store::Transcript &tr = **t;
  json segments = json::array();
  for (const auto &s : tr.segments) {
    segments.push_back({{"start_ms", s.start_ms},
                        {"end_ms", s.end_ms},
                        {"text", s.text},
                        {"avg_logprob", s.avg_logprob},
                        {"no_speech_prob", s.no_speech_prob}});
  }
  return json{{"recording", tr.recording}, {"model", tr.model},           {"backend", tr.backend},
              {"language", tr.language},   {"created_at", tr.created_at}, {"rtf", tr.rtf},
              {"segments", segments}};
}

std::expected<json, ApiError> SearchQuery(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto q = p.find("q");
  if (q == p.end() || !q->is_string() || q->get<std::string>().empty()) {
    return std::unexpected(Invalid("\"q\" must be a non-empty string"));
  }
  auto hits = store::Search(db, q->get<std::string>(), LimitParam(p, 50));
  if (!hits) {
    // FTS5 syntax errors land here too: the caller's query, not the store.
    return std::unexpected(Invalid("bad query: " + hits.error().message));
  }
  json out = json::array();
  for (const auto &h : *hits) {
    out.push_back({{"recording", h.recording},
                   {"start_ms", h.start_ms},
                   {"end_ms", h.end_ms},
                   {"text", h.text}});
  }
  return json{{"hits", out}};
}

std::expected<json, ApiError> SettingsGet(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto key = p.find("key");
  if (key == p.end() || !key->is_string()) {
    return std::unexpected(Invalid("\"key\" must be a string"));
  }
  auto v = store::GetSetting(db, key->get<std::string>());
  if (!v) {
    return std::unexpected(FromDb(v.error()));
  }
  return json{{"key", *key}, {"value", v->has_value() ? json::parse(**v) : json(nullptr)}};
}

std::expected<json, ApiError> SettingsSet(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto key = p.find("key");
  const auto value = p.find("value");
  if (key == p.end() || !key->is_string() || value == p.end()) {
    return std::unexpected(Invalid(R"(needs "key" (a string) and "value")"));
  }
  if (auto ok = store::SetSetting(db, key->get<std::string>(), value->dump()); !ok) {
    return std::unexpected(FromDb(ok.error()));
  }
  return json{{"key", *key}, {"value", *value}};
}

json JobJson(const store::Job &j) {
  return json{{"id", j.id},
              {"kind", j.kind},
              {"ref_id", j.ref_id ? json(*j.ref_id) : json(nullptr)},
              {"state", store::ToString(j.state)},  // GCOVR_EXCL_LINE: gcc's exception cleanup
              {"attempts", j.attempts},
              {"not_before", j.not_before},
              {"last_error", j.last_error},
              {"created_at", j.created_at},
              {"updated_at", j.updated_at}};
}

std::expected<json, ApiError> JobsGet(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto id = IntParam(p, "id");
  if (!id) {
    return std::unexpected(id.error());
  }
  auto j = store::GetJob(db, *id);
  if (!j) {
    return std::unexpected(FromDb(j.error()));
  }
  if (!j->has_value()) {
    return std::unexpected(NotFound("no job " + std::to_string(*id)));
  }
  return JobJson(**j);
}

std::expected<json, ApiError> JobsList(Context & /*ctx*/, store::Db &db, const json &p) {
  auto list = store::ListJobs(db, LimitParam(p, 0));
  if (!list) {
    return std::unexpected(FromDb(list.error()));
  }
  json out = json::array();
  for (const auto &j : *list) {
    out.push_back(JobJson(j));
  }
  return json{{"jobs", out}};
}

// risk: the registry's for this draft (EffectiveRisk), never the draft's own
// claim; null for an action type no connector has registered now.
json ActionJson(const store::StoredAction &a, const planner::SchemaRegistry &registry) {
  const json draft = json::parse(a.payload_json, nullptr, false);
  const planner::ActionType *type = registry.Find(a.connector, a.type);
  const auto params = draft.is_object() ? draft.find("params") : draft.end();
  json risk = nullptr;
  if (type != nullptr) {
    risk = std::string(planner::ToString(
        planner::EffectiveRisk(*type, params != draft.end() ? *params : json::object())));
  }
  return json{
      {"id", a.id},
      {"item", a.item},
      {"recording", a.recording},
      {"connector", a.connector},
      {"type", a.type},
      {"state", a.state},
      {"revision", a.revision},
      {"author", a.author},
      {"draft", draft},
      {"updated_at", a.updated_at},
      {"confirmed_revision", a.confirmed_revision ? json(*a.confirmed_revision) : json(nullptr)},
      {"idempotency_key", a.idempotency_key},
      {"risk", risk}};
}

// ActionJson with its latest run: {id, rev, started_at, finished_at,
// outcome, result, error}, or null if it hasn't run.
std::expected<json, ApiError> ActionWithRun(store::Db &db, const store::StoredAction &a,
                                            const planner::SchemaRegistry &registry) {
  json out = ActionJson(a, registry);
  const auto run = store::LastExecution(db, a.id);
  if (!run) {
    return std::unexpected(FromDb(run.error()));
  }
  out["last_run"] = nullptr;
  if (const auto &r = *run) {
    out["last_run"] = {{"id", r->id},
                       {"rev", r->rev},
                       {"started_at", r->started_at},
                       {"finished_at", r->finished_at ? json(*r->finished_at) : json(nullptr)},
                       {"outcome", r->outcome.empty() ? json(nullptr) : json(r->outcome)},
                       {"result", json::parse(r->result_json, nullptr, false)},
                       {"error", r->error.empty() ? json(nullptr) : json(r->error)}};
  }
  return out;
}

// What the lookups returned for an item ({} if it isn't an object).
json ItemContext(const store::StoredItem &i) {
  json c = json::parse(i.context_json, nullptr, false);
  return c.is_object() ? c : json::object();
}

std::expected<json, ApiError> ItemsList(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto rec = IntParam(p, "recording");
  if (!rec) {
    return std::unexpected(rec.error());
  }
  const auto items = store::ListItems(db, *rec);
  if (!items) {
    return std::unexpected(FromDb(items.error()));
  }
  json out = json::array();
  for (const auto &i : *items) {
    out.push_back({{"id", i.id},
                   {"recording", i.recording},
                   {"kind", i.kind},
                   {"text", i.text},
                   {"said", i.said},
                   {"start_ms", i.start_ms},
                   {"end_ms", i.end_ms},
                   {"intent", i.intent.empty() ? json(nullptr) : json(i.intent)},
                   {"context", ItemContext(i)}});
  }
  return json{{"items", out}};
}

// items.set_context@1 {item, pr}: replaces the pull request looked up for an
// item (stage 4 PR 5). A review re-anchored on a pull request that moved is
// checked at confirm against the diff it's now on.
std::expected<json, ApiError> ItemsSetContext(Context & /*ctx*/, store::Db &db, const json &p) {
  const auto id = IntParam(p, "item");
  if (!id) {
    return std::unexpected(id.error());
  }
  const auto pr = p.find("pr");
  if (pr == p.end() || !pr->is_object()) {
    return std::unexpected(Invalid(R"(needs "pr", an object)"));
  }
  const auto item = store::GetItem(db, *id);
  if (!item) {
    return std::unexpected(FromDb(item.error()));
  }
  if (!item->has_value()) {
    return std::unexpected(NotFound("no item " + std::to_string(*id)));
  }
  json context = ItemContext(**item);
  context["pr"] = *pr;
  if (const auto ok = store::SetItemContext(db, *id, context.dump()); !ok) {
    return std::unexpected(FromDb(ok.error()));
  }
  return json{{"item", *id}, {"context", context}};
}

std::expected<json, ApiError> ActionsList(Context &ctx, store::Db &db, const json &p) {
  std::optional<std::int64_t> recording;
  if (p.contains("recording")) {
    const auto rec = IntParam(p, "recording");
    if (!rec) {
      return std::unexpected(rec.error());
    }
    recording = *rec;
  }
  const auto actions = store::ListActions(db, recording);
  if (!actions) {
    return std::unexpected(FromDb(actions.error()));
  }
  const auto registry = ctx.schemas().Snapshot();
  json out = json::array();
  for (const auto &a : *actions) {
    auto one = ActionWithRun(db, a, *registry);
    if (!one) {
      return std::unexpected(one.error());
    }
    out.push_back(std::move(*one));
  }
  return json{{"actions", out}};
}

std::expected<json, ApiError> ActionsGet(Context &ctx, store::Db &db, const json &p) {
  const auto id = IntParam(p, "id");
  if (!id) {
    return std::unexpected(id.error());
  }
  const auto a = store::GetAction(db, *id);
  if (!a) {
    return std::unexpected(FromDb(a.error()));
  }
  if (!a->has_value()) {
    return std::unexpected(NotFound("no action " + std::to_string(*id)));
  }
  return ActionWithRun(db, **a, *ctx.schemas().Snapshot());
}

// One step of an action's life (actions/lifecycle.hpp):
// {action, move, rev, draft? (edit), result? (succeed, fail, undo), error?}.
// rev is the revision the app is showing; a move from a stale view is
// refused. Confirming checks the draft in full first. Returns the action as
// it now is, with {from, to, execution}, and emits action.changed.
std::expected<json, ApiError> ActionsMove(Context &ctx, store::Db &db, const json &p) {
  const auto id = IntParam(p, "action");
  if (!id) {
    return std::unexpected(id.error());
  }
  const auto rev = IntParam(p, "rev");
  if (!rev) {
    return std::unexpected(rev.error());
  }
  const auto move_it = p.find("move");
  const auto move = move_it != p.end() && move_it->is_string()
                        ? actions::ParseMove(move_it->get<std::string>())
                        : std::nullopt;
  if (!move) {
    return std::unexpected(Invalid(R"("move" must be one of the moves in actions/lifecycle.hpp)"));
  }
  const auto action = store::GetAction(db, *id);
  if (!action) {
    return std::unexpected(FromDb(action.error()));
  }
  if (!action->has_value()) {
    return std::unexpected(NotFound("no action " + std::to_string(*id)));
  }
  const store::StoredAction &a = **action;
  store::MoveRequest req{.action = *id,
                         .move = *move,
                         .rev = *rev,
                         .payload_json = {},
                         .result_json = {},
                         .error = {}};

  if (*move == actions::Move::kEdit) {
    const auto draft = p.find("draft");
    // Saved as typed (autosave keeps unfinished work); checked in full at
    // confirm. It stays the same kind of action.
    if (draft == p.end() || !draft->is_object() ||
        draft->value("connector", std::string()) != a.connector ||
        draft->value("type", std::string()) != a.type) {
      return std::unexpected(
          Invalid(R"("draft" must be an object with this action's connector and type)"));
    }
    req.payload_json = draft->dump();
  }
  if (*move == actions::Move::kConfirm) {
    const json draft = json::parse(a.payload_json, nullptr, false);
    const auto item = store::GetItem(db, a.item);
    if (!item) {
      return std::unexpected(FromDb(item.error()));
    }
    const json context =
        *item ? json::parse((*item)->context_json, nullptr, false) : json::object();
    const auto lines = planner::PrLines(context);
    const auto errors = planner::Validate(*ctx.schemas().Snapshot(), draft, planner::Stage::kFinal,
                                          lines ? &*lines : nullptr);
    if (!errors.empty()) {
      std::string message = "the draft isn't complete:";
      for (const auto &e : errors) {
        message +=
            " " + (e.path.empty() ? std::string("(draft)") : e.path) + ": " + e.message + ";";
      }
      return std::unexpected(
          ApiError{.status = MN_E_INVALID, .code = "invalid_draft", .message = message});
    }
  }
  for (const char *key : {"result", "error"}) {
    const auto it = p.find(key);
    if (it == p.end()) {
      continue;
    }
    if (std::string_view(key) == "result" ? !it->is_object() : !it->is_string()) {
      return std::unexpected(Invalid(R"("result" must be an object, "error" a string)"));
    }
    (std::string_view(key) == "result" ? req.result_json : req.error) =
        it->is_string() ? it->get<std::string>() : it->dump();
  }

  const auto moved = store::MoveAction(db, req, ctx.Now());
  if (!moved) {
    return std::unexpected(FromDb(moved.error()));
  }
  if (!*moved) {
    switch (moved->error()) {
      case store::MoveRefusal::kNotAllowed:
        return std::unexpected(ApiError{.status = MN_E_INVALID,
                                        .code = "not_allowed",
                                        .message = "can't " +
                                                   std::string(actions::ToString(*move)) +
                                                   " an action that is " + a.state});
      case store::MoveRefusal::kStaleRevision:
        return std::unexpected(ApiError{.status = MN_E_INVALID,
                                        .code = "stale_revision",
                                        .message = "the action has changed (revision " +
                                                   std::to_string(a.revision) + "); reload it"});
      case store::MoveRefusal::kNoAction:  // GCOVR_EXCL_LINE: looked up just above
        break;                             // GCOVR_EXCL_LINE
    }
    return std::unexpected(NotFound("no action " + std::to_string(*id)));  // GCOVR_EXCL_LINE
  }
  const auto now = store::GetAction(db, *id);
  if (!now || !now->has_value()) {
    return std::unexpected(  // GCOVR_EXCL_LINE: it was just moved, under the same lock
        ApiError{.status = MN_E_IO, .code = "store", .message = "the action vanished"});
  }
  const store::MoveOutcome &o = **moved;
  // GCOVR_EXCL_START: gcc's exception cleanup for the json, which gcov
  // counts as a line of its own.
  ctx.Emit(json{{"type", "action.changed"},
                {"action", *id},
                {"state", actions::ToString(o.to)},
                {"revision", o.revision}}
               .dump());
  // GCOVR_EXCL_STOP
  auto full = ActionWithRun(db, **now, *ctx.schemas().Snapshot());
  if (!full) {
    return std::unexpected(full.error());
  }
  json out = std::move(*full);
  out["from"] = actions::ToString(o.from);
  out["to"] = actions::ToString(o.to);
  out["execution"] = o.execution != 0 ? json(o.execution) : json(nullptr);
  return out;
}

// The model the user picked for `kind` (the setting models.<kind>), if it's
// still one the registry offers; else the registry's default for this device.
std::expected<const models::Model *, ApiError> Chosen(Context &ctx, store::Db &db,
                                                      models::Kind kind) {
  auto v = store::GetSetting(db, "models." + std::string(models::ToString(kind)));
  if (!v) {
    return std::unexpected(FromDb(v.error()));
  }
  if (v->has_value()) {
    const json picked = json::parse(**v, nullptr, false);
    const models::Model *m =
        picked.is_string() ? ctx.registry().Find(picked.get<std::string>()) : nullptr;
    if (m != nullptr && m->kind == kind) {
      return m;
    }
  }
  return ctx.registry().Default(kind, ctx.device());
}

json IdOrNull(const models::Model *m) { return m != nullptr ? json(m->id) : json(nullptr); }

std::expected<json, ApiError> ModelsList(Context &ctx, store::Db &db, const json & /*params*/) {
  json chosen = json::object();
  std::vector<const models::Model *> picks;
  for (const models::Kind kind : {models::Kind::kAsr, models::Kind::kVad, models::Kind::kLlm}) {
    auto m = Chosen(ctx, db, kind);
    if (!m) {
      return std::unexpected(m.error());
    }
    chosen[std::string(models::ToString(kind))] = IdOrNull(*m);
    picks.push_back(*m);
  }
  json out = json::array();
  for (const models::Model &m : ctx.registry().models()) {
    json classes = json::array();
    for (const models::DeviceClass c : m.classes) {
      classes.push_back(models::ToString(c));
    }
    out.push_back({{"id", m.id},
                   {"kind", models::ToString(m.kind)},  // GCOVR_EXCL_LINE: cleanup
                   {"file", m.file},
                   {"url", m.url},
                   {"sha256", Hex(m.sha256)},
                   {"bytes", m.bytes},
                   {"min_ram_mb", m.min_ram_mb},
                   {"classes", classes},
                   {"license", m.license},
                   {"state", models::ToString(models::Check(m, ctx.models_dir()))},
                   {"default", ctx.registry().Default(m.kind, ctx.device()) == &m},
                   {"chosen", std::ranges::find(picks, &m) != picks.end()}});
  }  // GCOVR_EXCL_LINE: gcc's exception cleanup of the loop's temporaries
  return json{{"device",
               {{"class", models::ToString(ctx.device().cls)},
                {"ram_mb", ctx.device().ram_mb},
                {"gpu", ctx.device().gpu}}},
              {"models_dir", ctx.models_dir().string()},
              {"chosen", chosen},
              {"models", out}};
}

std::expected<json, ApiError> ModelsSelect(Context &ctx, store::Db &db, const json &p) {
  const std::string *kind_name = p.contains("kind") && p["kind"].is_string()
                                     ? p["kind"].get_ptr<const std::string *>()
                                     : nullptr;
  const auto kind = kind_name != nullptr ? models::ParseKind(*kind_name) : std::nullopt;
  const auto id = p.find("id");
  if (!kind || id == p.end() || !(id->is_string() || id->is_null())) {
    return std::unexpected(
        Invalid(R"(needs "kind" (asr, vad or llm) and "id" (a string or null))"));
  }
  if (id->is_string()) {
    const models::Model *m = ctx.registry().Find(id->get<std::string>());
    if (m == nullptr) {
      return std::unexpected(NotFound("no model \"" + id->get<std::string>() + "\""));
    }
    if (m->kind != *kind || !m->RunsOn(ctx.device().cls)) {
      return std::unexpected(Invalid(m->id + " isn't a " + *kind_name + " model for a " +
                                     std::string(models::ToString(ctx.device().cls))));
    }
  }
  // null clears the choice: back to the default.
  if (auto ok = store::SetSetting(db, "models." + *kind_name, id->dump()); !ok) {
    return std::unexpected(FromDb(ok.error()));
  }
  auto now = Chosen(ctx, db, *kind);
  if (!now) {
    return std::unexpected(now.error());  // GCOVR_EXCL_LINE: the write just above worked
  }
  return json{{"kind", *kind_name}, {"chosen", IdOrNull(*now)}};
}

// GCOVR_EXCL_BR_STOP

// GCOVR_EXCL_BR_START: as above.
std::string Base64(std::span<const std::byte> data) {
  constexpr std::string_view kChars =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  for (std::size_t i = 0; i < data.size(); i += 3) {
    const std::size_t n = std::min<std::size_t>(3, data.size() - i);
    std::uint32_t v = 0;
    for (std::size_t k = 0; k < 3; ++k) {
      v = (v << 8U) | (k < n ? std::to_integer<std::uint32_t>(data[i + k]) : 0U);
    }
    for (std::size_t k = 0; k < 4; ++k) {
      out += k <= n ? kChars[(v >> (18U - (6U * k))) & 0x3FU] : '=';
    }
  }
  return out;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup

// A secret's value, for the host to save after secrets.changed.
std::expected<json, ApiError> SecretsGet(Context &ctx, store::Db & /*db*/, const json &p) {
  const auto name = p.find("name");
  if (name == p.end() || !name->is_string()) {
    return std::unexpected(Invalid(R"("name" must be a secret's name)"));
  }
  const auto value = ctx.secrets().Get(name->get<std::string>());
  if (!value && value.error() == secrets::SecretError::kBadName) {
    return std::unexpected(Invalid("no such secret name"));
  }
  if (!value && value.error() != secrets::SecretError::kNotFound) {
    return std::unexpected(
        ApiError{.status = MN_E_CRYPTO, .code = "secret", .message = "can't read it"});
  }
  return json{{"name", *name}, {"value", value ? json(Base64(*value)) : json(nullptr)}};
}

std::expected<json, ApiError> RegisterConnector(Context &ctx, store::Db & /*db*/, const json &p) {
  const auto def = p.find("definition");
  if (def == p.end() || !def->is_object()) {
    return std::unexpected(Invalid(R"("definition" must be a connector definition (an object))"));
  }
  if (auto added = ctx.schemas().Add(def->dump()); !added) {
    return std::unexpected(Invalid(added.error()));
  }
  // What the planner can draft for it now.
  const std::string connector = def->at("connector").get<std::string>();
  const auto now = ctx.schemas().Snapshot();
  json actions = json::array();
  int version = 0;
  for (const planner::ActionType *a : now->All()) {
    if (a->connector == connector) {
      actions.push_back(a->type);
      version = a->version;
    }
  }
  return json{{"connector", connector}, {"version", version}, {"actions", actions}};
}

#if defined(MICNOTE_HAVE_CLOUD)
std::expected<json, ApiError> CloudPreview(Context &ctx, store::Db &db, const json &p) {
  const auto item = IntParam(p, "item");
  if (!item) {
    return std::unexpected(item.error());
  }
  auto prepared = jobs::PrepareCloud(db, *item, ctx.cloud_deps());
  if (!prepared) {
    const jobs::PrepareError &e = prepared.error();
    switch (e.kind) {
      case jobs::PrepareError::Kind::kNotFound:
        return std::unexpected(NotFound(e.message));
      case jobs::PrepareError::Kind::kNoAction:
        return std::unexpected(
            ApiError{.status = MN_E_INVALID, .code = "no_action", .message = e.message});
      case jobs::PrepareError::Kind::kStore:
        break;
    }
    return std::unexpected(ApiError{.status = MN_E_IO, .code = "store", .message = e.message});
  }
  const planner::CloudRequest &r = prepared->request;
  return json{{"item", *item},
              {"model", prepared->model},
              {"body", r.body},
              {"bytes", r.body.size()},  // GCOVR_EXCL_LINE: cleanup
              {"hash", r.hash},
              {"redactions", r.redactor.Count()},  // GCOVR_EXCL_LINE: cleanup
              {"can_send", static_cast<bool>(ctx.cloud_deps().http)}};
}
#endif
// GCOVR_EXCL_BR_STOP

const std::map<std::string, Handler, std::less<>> &Methods() {
  // GCOVR_EXCL_BR_START: the static's guard and the table's cleanup.
  static const std::map<std::string, Handler, std::less<>> kMethods = {
      {"devices.list@1", DevicesList},
      {"recordings.list@1", RecordingsList},
      {"recordings.get@1", RecordingsGet},
      {"recordings.delete@1", RecordingsDelete},
      {"recordings.audio@1", RecordingsAudio},
      {"transcripts.get@1", TranscriptsGet},
      {"search.query@1", SearchQuery},
      {"settings.get@1", SettingsGet},
      {"settings.set@1", SettingsSet},
      {"jobs.get@1", JobsGet},
      {"jobs.list@1", JobsList},
      {"models.list@1", ModelsList},
      {"models.select@1", ModelsSelect},
      {"items.list@1", ItemsList},
      {"items.set_context@1", ItemsSetContext},
      {"actions.list@1", ActionsList},
      {"actions.get@1", ActionsGet},
      {"actions.move@1", ActionsMove},
#if defined(MICNOTE_HAVE_CLOUD)
      {"planner.cloud_preview@1", CloudPreview},
#endif
      {"planner.register_connector@1", RegisterConnector},
      {"secrets.get@1", SecretsGet},
  };
  // GCOVR_EXCL_BR_STOP
  return kMethods;
}

}  // namespace

// GCOVR_EXCL_BR_START: as for the handlers: the rest of this file is
// Context's plumbing, whose decisions context_test.cpp covers one by one.
std::string ErrorJson(const ApiError &e) {
  return json{{"error", {{"code", e.code}, {"message", e.message}}}}.dump();
}

Context::Context(fs::path data_dir, std::unique_ptr<secrets::Secrets> secrets, store::Db db,
                 models::Registry registry, mn_event_fn on_event, void *user_data,
                 ContextOptions options)
    : data_dir_(std::move(data_dir)),
      secrets_(std::move(secrets)),
      db_(std::move(db)),
      registry_(std::move(registry)),
      on_event_(on_event),
      user_data_(user_data),
      options_(std::move(options)) {
  if (options_.models_dir.empty()) {
    options_.models_dir = data_dir_ / "models";
  }
  device_ = options_.device ? *options_.device : models::ThisDevice();
  if (!options_.now) {
    options_.now = NowMs;
  }
  if (!options_.open) {
    options_.open = [](const std::string &path)
        -> std::expected<std::unique_ptr<transport::Transport>, transport::TransportError> {
      auto port = transport::UsbSerial::Open(path);
      if (!port) {
        return std::unexpected(port.error());
      }
      return std::move(*port);
    };
  }
  queue_ = std::make_unique<jobs::JobQueue>(
      [this](const std::function<void(store::Db &)> &fn) {  // GCOVR_EXCL_LINE: as above
        const std::scoped_lock lock(db_mutex_);
        fn(db_);
      },
      [this](const std::string &event) { Emit(event); }, options_.now);
  transcribe_deps_ = jobs::TranscribeDeps{.data_dir = data_dir_,
                                          .secrets = secrets_.get(),
                                          .engine = options_.engine,
                                          .options = options_.asr,
                                          .on_transcript = {}};
  sync_deps_ = jobs::SyncDeps{.data_dir = data_dir_,
                              .secrets = secrets_.get(),
                              .open = options_.open,
                              .timeout = options_.link_timeout,
                              .on_recording = {}};
  lookups_ = std::make_unique<HostLookups>([this](const std::string &e) { Emit(e); },
                                           options_.lookup_timeout);
  if (!options_.fetch) {
    options_.fetch = [this](const planner::Item &item) { return lookups_->Fetch(item); };
  }
#if defined(MICNOTE_HAVE_CLOUD)
  cloud_deps_ = jobs::CloudDeps{.registry = &schemas_,
                                .utc_offset = options_.utc_offset,
                                .http = options_.http,
                                .base_url = options_.claude_base_url.empty()
                                                ? std::string("https://api.anthropic.com")
                                                : options_.claude_base_url,
                                .secrets = secrets_.get(),
                                .wait = options_.claude_wait};
  if (options_.http) {
    queue_->Register("cloud_draft",
                     [this](jobs::JobContext &ctx) { return RunCloudDraft(ctx, cloud_deps_); });
  }
#endif
  if (options_.llm) {
    plan_deps_ = jobs::PlanDeps{.llm = options_.llm,
                                .registry = &schemas_,
                                .fetch = options_.fetch,
                                .utc_offset = options_.utc_offset};
    // Transcription chains into planning.
    transcribe_deps_.on_transcript = [this](std::int64_t rec) {
      [[maybe_unused]] const auto queued = queue_->Submit("plan", rec, "{}");
    };
    queue_->Register("plan", [this](jobs::JobContext &ctx) { return RunPlan(ctx, plan_deps_); });
    queue_->Register("redraft",
                     [this](jobs::JobContext &ctx) { return RunRedraft(ctx, plan_deps_); });
  }
  if (options_.engine) {
    // Sync chains into transcription (§4.8).
    sync_deps_.on_recording = [this](std::int64_t rec) {
      [[maybe_unused]] const auto queued = queue_->Submit("transcribe", rec, "{}");
    };
    queue_->Register("transcribe", [this](jobs::JobContext &ctx) {
      return RunTranscribe(ctx, transcribe_deps_);
    });
  }
  queue_->Register("sync", [this](jobs::JobContext &ctx) { return RunSync(ctx, sync_deps_); });
  pair_deps_ = jobs::PairDeps{.secrets = secrets_.get(),
                              .open = options_.open,
                              .timeout = options_.link_timeout,
                              .confirm_wait = options_.pair_confirm_wait};
  queue_->Register("pair", [this](jobs::JobContext &ctx) { return RunPair(ctx, pair_deps_); });
  if (options_.run_jobs) {
    [[maybe_unused]] const auto started = queue_->Start();
  }
}

Context::~Context() {
  lookups_->Close();  // a job waiting for the app gives up at once
  queue_->Stop();
  std::error_code ec;
  fs::remove_all(data_dir_ / "playback", ec);  // no decrypted audio left behind
}

Context::Submitted Context::Submit(std::string_view method, std::string_view params_json) {
  const auto reject = [](mn_status status, std::string code, std::string message) {
    return Submitted{
        .status = status,
        .job = 0,
        .error_json = ErrorJson(
            ApiError{.status = status, .code = std::move(code), .message = std::move(message)})};
  };
  const json params =
      params_json.empty() ? json::object() : json::parse(params_json, nullptr, false);
  if (params.is_discarded() || !params.is_object()) {
    return reject(MN_E_INVALID, "invalid_params", "params must be a JSON object");
  }
  std::string kind;
  std::optional<std::int64_t> ref;
  if (method == "sync.run@1" || method == "devices.pair@1") {
    if (!params.contains("usb") || !params["usb"].is_string()) {
      return reject(MN_E_INVALID, "invalid_params", R"("usb" must be a string)");
    }
    kind = method == "sync.run@1" ? "sync" : "pair";
  } else if (method == "transcribe.run@1" || method == "planner.plan@1") {
    kind = method == "planner.plan@1" ? "plan" : "transcribe";
    if (!queue_->Handles(kind)) {
      return reject(MN_E_MODEL, "no_engine",
                    kind == "plan" ? "no language model" : "this build has no speech engine");
    }
    const auto rec = IntParam(params, "recording");
    if (!rec) {
      return reject(MN_E_INVALID, "invalid_params", rec.error().message);
    }
    ref = *rec;
  } else if (method == "planner.redraft@1") {
    kind = "redraft";
    if (!queue_->Handles(kind)) {
      return reject(MN_E_MODEL, "no_engine", "no language model");
    }
    const auto action = IntParam(params, "action");
    if (!action) {
      return reject(MN_E_INVALID, "invalid_params", action.error().message);
    }
    const auto it = params.find("instruction");
    if (it == params.end() || !it->is_string() || it->get<std::string>().empty() ||
        it->get<std::string>().size() > jobs::kMaxInstruction) {
      return reject(MN_E_INVALID, "invalid_params",
                    R"("instruction" must be what to change, up to 2000 characters)");
    }
    ref = *action;
#if defined(MICNOTE_HAVE_CLOUD)
  } else if (method == "planner.cloud_draft@1") {
    kind = "cloud_draft";
    if (!queue_->Handles(kind)) {
      return reject(MN_E_MODEL, "no_https", "this build can't reach the Claude API");
    }
    const auto item = IntParam(params, "item");
    if (!item) {
      return reject(MN_E_INVALID, "invalid_params", item.error().message);
    }
    if (!params.contains("preview_hash") || !params["preview_hash"].is_string()) {
      return reject(MN_E_INVALID, "invalid_params",
                    R"("preview_hash" must be the hash planner.cloud_preview returned)");
    }
    ref = *item;
#endif
  } else {
    return reject(MN_E_INVALID, "unknown_method", "no job method \"" + std::string(method) + "\"");
  }
  const auto id = queue_->Submit(kind, ref, params.dump());
  if (!id) {
    return reject(MN_E_IO, "store", id.error().message);
  }
  return Submitted{.status = MN_OK, .job = static_cast<std::uint64_t>(*id), .error_json = {}};
}

mn_status Context::Cancel(std::uint64_t job) {
  return queue_->Cancel(static_cast<std::int64_t>(job)) ? MN_OK : MN_E_NOT_FOUND;
}

std::expected<std::unique_ptr<Context>, ApiError> Context::Open(const mn_config &config) {
  if (config.data_dir == nullptr || (config.secrets == nullptr && config.secret_count != 0)) {
    return std::unexpected(Invalid("data_dir is required, and secrets when secret_count isn't 0"));
  }
  secrets::HostSecrets::Map held;
  for (std::size_t i = 0; i < config.secret_count; ++i) {
    const mn_secret &s =
        config.secrets[i];  // NOLINT(cppcoreguidelines-pro-bounds-pointer-arithmetic)
    if (s.name == nullptr || !secrets::ValidName(s.name) || (s.data == nullptr && s.len != 0)) {
      return std::unexpected(Invalid("every secret needs a valid name, and data for its length"));
    }
    const auto *b = reinterpret_cast<const std::byte *>(s.data);
    held[s.name] = std::vector<std::byte>(
        b, b + s.len);  // NOLINT(cppcoreguidelines-pro-bounds-pointer-arithmetic)
  }
  // The database key must come from the host, already saved: a key the core
  // made could be lost before the host stored it, and the database with it.
  const auto key = held.find(secrets::kDbKey);
  if (key == held.end() || key->second.size() != store::kDbKeySize) {
    return std::unexpected(ApiError{
        .status = MN_E_CRYPTO,
        .code = "no_db_key",
        .message = "secrets must hold db_key: 32 random bytes the host saves before opening"});
  }
  mn_event_fn on_event = config.on_event;
  void *ud = config.user_data;
  const bool owned = (config.flags & MN_EVENTS_OWNED) != 0;
  auto secrets = std::make_unique<secrets::HostSecrets>(
      std::move(held), [on_event, ud, owned](const std::string &name) {
        Deliver(on_event, ud, owned, json{{"type", "secrets.changed"}, {"names", {name}}}.dump());
      });
  ContextOptions options;
  options.events_owned = owned;
  if (config.models_dir != nullptr) {
    options.models_dir = fs::path(reinterpret_cast<const char8_t *>(config.models_dir));
  }
  return Open(fs::path(reinterpret_cast<const char8_t *>(config.data_dir)), std::move(secrets),
              config.on_event, ud, std::move(options));
}

std::expected<std::unique_ptr<Context>, ApiError> Context::Open(
    const fs::path &data_dir, std::unique_ptr<secrets::Secrets> secrets, mn_event_fn on_event,
    void *user_data, ContextOptions options) {
  auto registry = options.manifest_json.empty() ? models::Registry::Builtin()
                                                : models::Registry::Parse(options.manifest_json);
  if (!registry) {
    return std::unexpected(
        ApiError{.status = MN_E_INVALID, .code = "manifest", .message = registry.error().message});
  }
  std::error_code ec;
  fs::create_directories(data_dir, ec);
  if (!fs::is_directory(data_dir, ec)) {
    return std::unexpected(ApiError{
        .status = MN_E_IO, .code = "data_dir", .message = "can't create " + data_dir.string()});
  }
  fs::remove_all(data_dir / "playback", ec);  // left over from a crash
  auto key = secrets::GetOrCreate(*secrets, "db_key", store::kDbKeySize);
  if (!key) {
    return std::unexpected(
        ApiError{.status = MN_E_CRYPTO, .code = "secret", .message = "db_key unavailable"});
  }
  store::DbKey db_key{};
  std::ranges::copy(*key, db_key.begin());
  auto db = store::Db::Open(data_dir / "micnote.db", db_key);
  db_key.fill(std::byte{0});
  if (!db) {
    // SQLITE_NOTADB: the key in secure storage doesn't open this database.
    const bool wrong_key = db.error().code == 26;
    return std::unexpected(ApiError{.status = wrong_key ? MN_E_CRYPTO : MN_E_IO,
                                    .code = wrong_key ? "db_key_mismatch" : "store",
                                    .message = db.error().message});
  }
  if (auto migrated = store::Migrate(*db); !migrated) {
    return std::unexpected(FromDb(migrated.error()));
  }
  // Actions the app left mid-way when it last closed (actions/lifecycle.hpp).
  if (auto recovered = store::RecoverActions(*db, options.now ? options.now() : NowMs());
      !recovered) {
    return std::unexpected(FromDb(recovered.error()));  // GCOVR_EXCL_LINE: just migrated
  }
  return std::unique_ptr<Context>(new Context(data_dir, std::move(secrets), std::move(*db),
                                              std::move(*registry), on_event, user_data,
                                              std::move(options)));
}

void Context::Emit(const std::string &event_json) const {
  Deliver(on_event_, user_data_, options_.events_owned, event_json);
}

namespace {

// The lookups' methods, which don't touch the store: they run without the
// database, so the app can answer a lookup while a job waits for it.
std::expected<json, ApiError> Lookups(Context &ctx, const json &p) {
  const auto list = p.find("fetchers");
  std::vector<std::string> names;
  if (list == p.end() || !list->is_array()) {
    return std::unexpected(Invalid(R"("fetchers" must be a list of lookup names)"));
  }
  for (const json &n : *list) {
    if (!n.is_string()) {
      return std::unexpected(Invalid(R"("fetchers" must be a list of lookup names)"));
    }
    names.push_back(n.get<std::string>());
  }
  if (const std::string why = ctx.lookups().SetAnswered(names); !why.empty()) {
    return std::unexpected(Invalid(why));
  }
  return json{{"fetchers", ctx.lookups().Answered()}};
}

std::expected<json, ApiError> FetchResult(Context &ctx, const json &p) {
  const auto req = p.find("req");
  if (req == p.end() || !req->is_number_unsigned()) {
    return std::unexpected(Invalid(R"("req" must be the request's number)"));
  }
  const bool error = p.contains("error");
  if (error == p.contains("result")) {
    return std::unexpected(Invalid(R"(give "result" or "error")"));
  }
  if (!ctx.lookups().Answer(req->get<std::uint64_t>(),
                            error ? std::nullopt : std::optional<json>(p["result"]))) {
    return std::unexpected(NotFound("no lookup " + req->dump() + " is waiting (it timed out?)"));
  }
  return json::object();
}

}  // namespace

std::expected<std::string, ApiError> Context::Dispatch(std::string_view method,
                                                       std::string_view params_json) {
  const bool lookups = method == "planner.lookups@1";
  const bool answer = method == "planner.fetch_result@1";
  if (lookups || answer) {
    const json params =
        params_json.empty() ? json::object() : json::parse(params_json, nullptr, false);
    if (params.is_discarded() || !params.is_object()) {
      return std::unexpected(Invalid("params must be a JSON object"));
    }
    return (lookups ? Lookups(*this, params) : FetchResult(*this, params))
        .transform([](const json &result) { return result.dump(); });
  }
  const auto m = Methods().find(method);
  if (m == Methods().end()) {
    return std::unexpected(ApiError{.status = MN_E_INVALID,
                                    .code = "unknown_method",
                                    .message = "no method \"" + std::string(method) + "\""});
  }
  const json params =
      params_json.empty() ? json::object() : json::parse(params_json, nullptr, false);
  if (params.is_discarded() || !params.is_object()) {
    return std::unexpected(Invalid("params must be a JSON object"));
  }
  const std::scoped_lock lock(db_mutex_);
  return m->second(*this, db_, params).transform([](const json &result) {
    // Text from transcripts can hold invalid UTF-8: replace it, don't throw.
    return result.dump(-1, ' ', false, json::error_handler_t::replace);
  });
}

Context::Response Context::Call(std::string_view method, std::string_view params_json) {
  try {
    auto result = Dispatch(method, params_json);
    if (!result) {
      return Response{.status = result.error().status, .json = ErrorJson(result.error())};
    }
    return Response{.status = MN_OK, .json = std::move(*result)};
  } catch (const std::exception &e) {
    // A bug (or out of memory): reported, never thrown across the ABI.
    const ApiError internal{.status = MN_E_INTERNAL, .code = "internal", .message = e.what()};
    return Response{.status = MN_E_INTERNAL, .json = ErrorJson(internal)};
  }
}

// GCOVR_EXCL_BR_STOP

}  // namespace micnote::api
