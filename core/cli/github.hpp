// The CLI's GitHub lookups (stage 3 §4.7), with your token (GITHUB_TOKEN):
// read-only GETs to the GitHub REST API, only for an item whose action is a
// GitHub one.
// - github.repos: your 100 most recently pushed repositories, so a draft
//   can name one you said ("file it on micnote") in full;
// - github.pr: for a review, the pull request you named ("PR 12", "pull
//   request 12", "#12") in the one repository you named: its title,
//   author, branches, description and each file's diff, so comments land
//   on real lines.
// Without a token, or if GitHub can't be reached, the planner gets what
// repos.txt says, and the error is kept for the command to report.
#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <string>

#include "http/http.hpp"
#include "planner/planner.hpp"
#include <nlohmann/json.hpp>

namespace micnote::cli {

// Text sent to the model is capped: a file's diff, a description.
inline constexpr std::size_t kMaxPatch = 8000;
inline constexpr std::size_t kMaxDescription = 2000;
inline constexpr std::size_t kMaxFiles = 50;

class GitHub {
 public:
  GitHub(std::shared_ptr<http::Client> http, std::string token,
         std::string base_url = "https://api.github.com");  // GCOVR_EXCL_BR_LINE: cleanup

  // [{"full_name", "description"}]; asked once, then remembered.
  std::expected<nlohmann::json, std::string> Repos();
  // {"repo", "number", "title", "author", "base", "head", "state",
  // "description", "files": [{"path", "status", "patch"}]}.
  std::expected<nlohmann::json, std::string> PullRequest(const std::string &repo,
                                                         std::int64_t number);

  // `local` (LocalContext()) with what GitHub knows about `item`, if it's a
  // GitHub action.
  nlohmann::json Context(const planner::Item &item, nlohmann::json local);

  // The first error since the last call; empty if none.
  std::string TakeError();

 private:
  std::expected<nlohmann::json, std::string> Get(const std::string &path);
  void Note(const std::string &error);

  std::shared_ptr<http::Client> http_;
  std::string token_;
  std::string base_url_;
  std::mutex mu_;  // lookups run on the job queue's threads
  std::optional<nlohmann::json> repos_;
  std::string error_;
};

// The pull request number said, if any: "PR 12", "pull request 12",
// "PR number 12", "#12".
std::optional<std::int64_t> SaidPrNumber(const std::string &said);

}  // namespace micnote::cli
