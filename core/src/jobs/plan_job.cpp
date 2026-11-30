#include "jobs/plan_job.hpp"

#include <chrono>
#include <cstdlib>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "planner/action_validator.hpp"
#include "planner/diff.hpp"
#include "planner/grammar.hpp"
#include "store/repos.hpp"

namespace micnote::jobs {

namespace {

using nlohmann::json;
using Kind = JobError::Kind;

// GCOVR_EXCL_BR_START: as in transcribe_job.cpp, what's uncovered here is
// gcc's exception cleanup; jobs_test.cpp has a case for each outcome.
JobResult Fail(Kind kind, std::string message) {
  return std::unexpected(JobError{.kind = kind, .message = std::move(message)});
}

std::string Two(int n) { return (n < 10 ? "0" : "") + std::to_string(n); }

}  // namespace

planner::PlannerOptions PlanOptionsAt(const std::function<int(std::int64_t)> &utc_offset,
                                      std::int64_t unix_ms) {
  using namespace std::chrono;
  const int offset = utc_offset ? utc_offset(unix_ms) : 0;
  const year_month_day d{
      floor<days>(sys_time<milliseconds>(milliseconds(unix_ms) + minutes(offset)))};
  planner::PlannerOptions o;
  o.today = std::to_string(static_cast<int>(d.year())) + "-" +
            Two(static_cast<int>(static_cast<unsigned>(d.month()))) + "-" +
            Two(static_cast<int>(static_cast<unsigned>(d.day())));
  o.utc_offset =
      (offset < 0 ? "-" : "+") + Two(std::abs(offset) / 60) + ":" + Two(std::abs(offset) % 60);
  return o;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup

JobResult RunPlan(JobContext &ctx, const PlanDeps &deps) {
  const std::optional<std::int64_t> ref = ctx.job().ref_id;
  if (!ref) {
    return Fail(Kind::kFatal, "planner.plan needs a recording");
  }
  const std::int64_t id = *ref;
  store::DbResult<void> db_ok;
  std::optional<store::StoredRecording> rec;
  std::optional<store::Transcript> transcript;
  ctx.WithDb([&](store::Db &db) {
    auto r = store::GetRecording(db, id);
    auto t = store::GetTranscript(db, id);
    if (!r || !t) {
      db_ok = std::unexpected(r ? t.error() : r.error());
      return;
    }
    rec = std::move(*r);
    transcript = std::move(*t);
  });
  if (!db_ok) {
    return Fail(Kind::kRetryable, "store: " + db_ok.error().message);
  }
  if (!rec || !transcript) {
    return Fail(Kind::kFatal, "no transcript for recording " + std::to_string(id));
  }
  auto llm = deps.llm();
  if (!llm) {
    return Fail(Kind::kRetryable, "no language model");
  }
  const auto registry = deps.registry->Snapshot();

  const std::int64_t recorded = rec->start_unix_ms_fixed.value_or(rec->start_unix_ms);
  const planner::PlannerOptions options =
      PlanOptionsAt(deps.utc_offset, recorded != 0 ? recorded : ctx.Now());
  std::vector<planner::Line> lines;
  for (const auto &s : transcript->segments) {
    lines.push_back({.start_ms = s.start_ms, .end_ms = s.end_ms, .text = s.text});
  }
  std::vector<std::int64_t> markers;
  for (const auto &m : rec->markers) {
    markers.push_back(m.offset_ms);
  }
  const auto keep_going = [&] { return !ctx.Cancelled(); };
  const auto items = planner::Segment(**llm, *registry, lines, markers, options, keep_going);
  if (!items) {
    return items.error() == planner::LlmError::kCancelled
               ? Fail(Kind::kStopped, "stopped")
               : Fail(Kind::kFatal, "the language model couldn't split the transcript");
  }

  std::vector<store::PlannedItem> plan;
  for (std::size_t i = 0; i < items->size(); ++i) {
    const planner::Item &item = (*items)[i];
    store::PlannedItem p{.kind = item.kind,
                         .text = item.text,
                         .said = item.said,
                         .start_ms = item.start_ms,
                         .end_ms = item.end_ms,
                         .connector = {},
                         .action_type = {},
                         .draft_json = {},
                         .intent = {},
                         .context_json = "{}"};
    if (item.intent != nullptr) {
      p.intent = item.intent->connector + "." + item.intent->type;
      const json context = deps.fetch ? deps.fetch(item) : json::object();
      p.context_json = context.dump(-1, ' ', false, json::error_handler_t::replace);
      const auto draft = planner::Draft(**llm, item, context, options, {}, keep_going);
      if (!draft && draft.error() == planner::LlmError::kCancelled) {
        return Fail(Kind::kStopped, "stopped");
      }
      // A draft that failed, or that the validator refuses, leaves the item
      // as a note: better no draft than a wrong one.
      const auto diff = planner::PrLines(context);
      if (draft &&
          planner::Validate(*registry, *draft, planner::Stage::kDraft, diff ? &*diff : nullptr)
              .empty()) {
        p.connector = item.intent->connector;
        p.action_type = item.intent->type;
        p.draft_json = draft->dump(-1, ' ', false, json::error_handler_t::replace);
      }
    }
    plan.push_back(std::move(p));
    ctx.Progress(static_cast<int>((i + 1) * 100 / items->size()));
  }

  bool saved = false;
  ctx.WithDb([&](store::Db &db) {
    auto s = store::SavePlan(db, id, plan, ctx.Now());
    if (!s) {
      db_ok = std::unexpected(s.error());
      return;
    }
    saved = *s;
  });
  if (!db_ok) {
    return Fail(Kind::kRetryable, "store: " + db_ok.error().message);
  }
  if (!saved) {
    return Fail(Kind::kFatal, "this recording's actions have already been worked on");
  }
  ctx.Emit(json{{"type", "items.ready"}, {"recording", id}}.dump());
  return {};
}
JobResult RunRedraft(JobContext &ctx, const PlanDeps &deps) {
  const std::optional<std::int64_t> ref = ctx.job().ref_id;
  const json params = json::parse(ctx.job().params_json, nullptr, false);
  const auto it = params.is_object() ? params.find("instruction") : params.end();
  if (!ref || !params.is_object() || it == params.end() || !it->is_string() ||
      it->get<std::string>().empty() || it->get<std::string>().size() > kMaxInstruction) {
    return Fail(Kind::kFatal, "planner.redraft needs an action and an instruction");
  }
  const std::string instruction = it->get<std::string>();
  store::DbResult<void> db_ok;
  std::optional<store::StoredAction> action;
  std::optional<store::StoredItem> item;
  std::optional<store::StoredRecording> rec;
  ctx.WithDb([&](store::Db &db) {
    auto a = store::GetAction(db, *ref);
    if (!a || !*a) {
      db_ok = a ? store::DbResult<void>() : std::unexpected(a.error());
      return;
    }
    auto i = store::GetItem(db, (*a)->item);
    auto r = store::GetRecording(db, (*a)->recording);
    if (!i || !r) {
      db_ok = std::unexpected(i ? r.error() : i.error());
      return;
    }
    action = std::move(*a);
    item = std::move(*i);
    rec = std::move(*r);
  });
  if (!db_ok) {
    return Fail(Kind::kRetryable, "store: " + db_ok.error().message);
  }
  if (!action || !item) {
    return Fail(Kind::kFatal, "no action " + std::to_string(*ref));
  }
  if (action->state != "draft") {
    return Fail(Kind::kFatal, "action " + std::to_string(*ref) + " is " + action->state +
                                  ": only a draft can be redone");
  }
  const auto registry = deps.registry->Snapshot();
  const planner::ActionType *type = registry->Find(action->connector, action->type);
  if (type == nullptr) {
    return Fail(Kind::kFatal, "no action type " + action->connector + "." + action->type);
  }
  auto llm = deps.llm();
  if (!llm) {
    return Fail(Kind::kRetryable, "no language model");
  }
  const planner::Item target = {.kind = item->kind,
                                .text = item->text,
                                .said = item->said,
                                .start_ms = item->start_ms,
                                .end_ms = item->end_ms,
                                .intent = type};
  const std::int64_t recorded = rec ? rec->start_unix_ms_fixed.value_or(rec->start_unix_ms) : 0;
  const planner::PlannerOptions options =
      PlanOptionsAt(deps.utc_offset, recorded != 0 ? recorded : ctx.Now());
  // What was looked up when it was planned.
  json context = json::parse(item->context_json, nullptr, false);
  if (!context.is_object()) {
    context = json::object();
  }
  const json current = json::parse(action->payload_json, nullptr, false);
  const auto keep_going = [&] { return !ctx.Cancelled(); };
  auto draft = planner::Draft(**llm, target, context, options, instruction, keep_going, current);
  if (!draft) {
    return draft.error() == planner::LlmError::kCancelled
               ? Fail(Kind::kStopped, "stopped")
               : Fail(Kind::kFatal, "the language model couldn't redo the draft");
  }
  // The user's own fields (their attachments) stay.
  planner::KeepUserOnly(*draft, current);
  const auto lines = planner::PrLines(context);
  if (!planner::Validate(*registry, *draft, planner::Stage::kDraft, lines ? &*lines : nullptr)
           .empty()) {
    return Fail(Kind::kFatal, "the new draft doesn't fit the action; the old one is kept");
  }
  std::optional<std::int64_t> saved;
  ctx.WithDb([&](store::Db &db) {
    auto a = store::AddDraftRevision(db, item->id, action->connector, action->type, "planner_local",
                                     draft->dump(-1, ' ', false, json::error_handler_t::replace),
                                     ctx.Now());
    if (!a) {
      db_ok = std::unexpected(a.error());
      return;
    }
    saved = *a;
  });
  if (!db_ok) {
    return Fail(Kind::kRetryable, "store: " + db_ok.error().message);
  }
  if (!saved) {
    return Fail(Kind::kFatal, "action " + std::to_string(*ref) + " was confirmed meanwhile");
  }
  ctx.Emit(json{{"type", "action.drafted"},
                {"action", *saved},
                {"item", item->id},
                {"author", "planner_local"}}
               .dump());
  return {};
}
// GCOVR_EXCL_BR_STOP

}  // namespace micnote::jobs
