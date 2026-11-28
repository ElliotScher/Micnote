// Which lines of a pull request a review may comment on (stage 3 §4.2): the
// validator refuses a comment on any other line (action_validator.hpp).
// The input is the pull request's files as the GitHub lookup puts them in
// the planner's context (context.pr.files: [{"path", "patch"}], where patch
// is a unified diff as GitHub's API returns it). In each hunk
// ("@@ -12,5 +12,7 @@"), an unchanged line can be commented on from either
// side (LEFT with its old number, RIGHT with its new one), an added line
// only on the RIGHT, a removed one only on the LEFT. A file without a patch
// (binary, or too big for GitHub to show) has no lines to comment on.
#pragma once

#include <optional>
#include <string_view>

#include "planner/action_validator.hpp"
#include <nlohmann/json.hpp>

namespace micnote::planner {

// Adds one file's lines to `out`.
void AddPatchLines(std::string_view path, std::string_view patch, DiffLines &out);

// All the files' lines; files that aren't {"path": string, "patch": string}
// are skipped.
DiffLines LinesOf(const nlohmann::json &files);

// The lines of context.pr, if the context has a pull request; nullopt
// otherwise (and then no line can be checked).
std::optional<DiffLines> PrLines(const nlohmann::json &context);

}  // namespace micnote::planner
