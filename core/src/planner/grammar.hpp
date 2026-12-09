// Turns a schema (the subset schema_registry.hpp accepts) into a llama.cpp
// GBNF grammar, so a local model can only write JSON of that shape (stage 3
// §4.3). Properties come out in a fixed order: required ones, then optional.
#pragma once

#include <array>
#include <optional>
#include <string>
#include <string_view>

#include "planner/schema_registry.hpp"
#include <nlohmann/json.hpp>

namespace micnote::planner {

// schema must have passed CheckSchema(), except that a property may also have
// "x-nullable": true, which lets the model write null for it.
std::string ToGrammar(const nlohmann::json &schema);

// A quoted GBNF literal for `text`.
std::string GbnfLiteral(std::string_view text);

// The schema a drafting model fills in: the action's params, where a number,
// choice, date or address may be null and text or a list left empty, plus
// rationale and confidence. Nothing else is the model's to write.
nlohmann::json DraftSchema(const nlohmann::json &params_schema);

// Fields only the user fills (stage 4 PR 4; decided 2026-11-29): an email's
// attachments, and an issue's milestone (stage 4 PR 5: GitHub takes its
// number, which the planner can't know). A model never drafts them (they're
// left out of its grammar and dropped from what it answers), never sees them
// (they're taken out of the draft it's shown), and a new draft keeps the
// user's.
inline constexpr std::array<std::string_view, 2> kUserOnlyFields{"attachments", "milestone"};

// params without the user-only fields.
nlohmann::json WithoutUserOnly(nlohmann::json params);

// Puts `previous` draft's user-only fields into `draft` (both drafts:
// {params, ...}); a previous that isn't a draft adds nothing.
void KeepUserOnly(nlohmann::json &draft, const nlohmann::json &previous);

// The draft (docs/action-schema.md §3) from what the model wrote: blanks are
// dropped, and the required fields left without a value become
// missing_fields. Working that out here rather than asking the model is
// deliberate: small models list fields they filled, and loop. nullopt if the
// output isn't a draft at all. Validate() it next.
std::optional<nlohmann::json> FinishDraft(const ActionType &action, std::string_view model_output);

}  // namespace micnote::planner
