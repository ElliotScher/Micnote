// Feeds arbitrary text to the parsing of a model's answer into an action
// draft (local or cloud), and arbitrary connector definitions to the schema
// registry and the grammar writer: the app can register connectors.
//
// The first byte picks the mode:
//   even: the rest is a model's answer for one of the built-in actions (the
//         second byte picks which), finished as both planners do it:
//         FinishDraft(), Ground() against what was said, then Validate().
//         What comes out never has a user-only field (an email's
//         attachments, an issue's milestone), a value that wasn't said, or
//         a field outside the action's schema.
//   odd:  the rest is a connector definition. If the registry takes it, its
//         grammar and draft schema must be written without an exception.
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string_view>

#include "planner/action_validator.hpp"
#include "planner/grammar.hpp"
#include "planner/planner.hpp"
#include "planner/schema_registry.hpp"
#include <nlohmann/json.hpp>

namespace {

using micnote::planner::SchemaRegistry;

const SchemaRegistry &Registry() {
  static const SchemaRegistry kRegistry = SchemaRegistry::Builtin().value();
  return kRegistry;
}

void ModelAnswer(std::uint8_t pick, std::string_view answer) {
  const auto all = Registry().All();
  const auto &action = *all[pick % all.size()];
  auto draft = micnote::planner::FinishDraft(action, answer);
  if (!draft) {
    return;
  }
  // What was said: the answer itself, so grounding keeps as much as it can.
  micnote::planner::Ground(*draft, action, std::string(answer), nlohmann::json::object());
  for (const auto &[key, value] : (*draft)["params"].items()) {
    if (std::ranges::find(micnote::planner::kUserOnlyFields, key) !=
        micnote::planner::kUserOnlyFields.end()) {
      __builtin_trap();  // a model must never fill these
    }
  }
  if (!micnote::planner::Validate(Registry(), *draft, micnote::planner::Stage::kDraft).empty()) {
    return;
  }
  for (const auto &[key, value] : (*draft)["params"].items()) {
    if (!action.params_schema["properties"].contains(key)) {
      __builtin_trap();
    }
  }
}

void Definition(std::string_view definition) {
  SchemaRegistry registry;
  if (!registry.Add(definition)) {
    return;
  }
  for (const auto *action : registry.All()) {
    const auto schema = micnote::planner::DraftSchema(action->params_schema);
    (void)micnote::planner::ToGrammar(schema);
  }
}

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
  if (size < 2) {
    return 0;
  }
  const std::string_view rest(reinterpret_cast<const char *>(data) + 2, size - 2);
  if ((data[0] & 1) == 0) {
    ModelAnswer(data[1], rest);
  } else {
    Definition(std::string_view(reinterpret_cast<const char *>(data) + 1, size - 1));
  }
  return 0;
}
