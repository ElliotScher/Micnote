// Feeds arbitrary JSON to the action draft validator, as a model's output
// shaped by injected text could be. The first byte picks a diff for review
// comments to be checked against; the rest is the draft.
//
// Oracles: no crash or uncaught exception; a draft valid when final is valid
// as a draft too; a valid draft names an action the registry has, and every
// field it fills is one of that action's.
#include <cstddef>
#include <cstdint>
#include <string_view>

#include "planner/action_validator.hpp"
#include "planner/schema_registry.hpp"
#include <nlohmann/json.hpp>

namespace {

using micnote::planner::DiffLines;
using micnote::planner::SchemaRegistry;
using micnote::planner::Stage;
using micnote::planner::Validate;

const SchemaRegistry &Registry() {
  static const SchemaRegistry kRegistry = SchemaRegistry::Builtin().value();
  return kRegistry;
}

const DiffLines &Diff() {
  static const DiffLines kDiff{{{"src/main.c", "RIGHT"}, {1, 2, 3, 10}},
                               {{"src/main.c", "LEFT"}, {1, 4}},
                               {{"README.md", "RIGHT"}, {7}}};
  return kDiff;
}

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
  if (size == 0) {
    return 0;
  }
  const DiffLines *diff = (data[0] & 1) != 0 ? &Diff() : nullptr;
  const std::string_view text(reinterpret_cast<const char *>(data) + 1, size - 1);
  const auto draft = nlohmann::json::parse(text, nullptr, /*allow_exceptions=*/false);
  if (draft.is_discarded()) {
    return 0;
  }

  const bool final_ok = Validate(Registry(), draft, Stage::kFinal, diff).empty();
  const bool draft_ok = Validate(Registry(), draft, Stage::kDraft, diff).empty();
  if (final_ok && !draft_ok) {
    __builtin_trap();
  }
  if (draft_ok) {
    const auto *action =
        Registry().Find(draft["connector"].get<std::string>(), draft["type"].get<std::string>());
    if (action == nullptr) {
      __builtin_trap();
    }
    for (const auto &[key, value] : draft["params"].items()) {
      if (!action->params_schema["properties"].contains(key)) {
        __builtin_trap();
      }
    }
    (void)micnote::planner::EffectiveRisk(*action, draft["params"]);
  }
  return 0;
}
