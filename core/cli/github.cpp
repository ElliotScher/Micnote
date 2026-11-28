#include "github.hpp"

#include <algorithm>
#include <cctype>
#include <charconv>
#include <ranges>
#include <set>
#include <utility>
#include <vector>

namespace micnote::cli {

namespace {

using nlohmann::json;

// GCOVR_EXCL_BR_START: from here, what gcov reports uncovered is gcc's
// exception cleanup for strings and json temporaries; github_test.cpp has a
// case for each decision, and line coverage still applies.

std::string Lower(std::string s) {
  std::ranges::transform(s, s.begin(),
                         [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

bool WordChar(char c) {
  return std::isalnum(static_cast<unsigned char>(c)) != 0 || c == '_' || c == '-' || c == '.' ||
         c == '/';
}

// `name` as a whole word of `text` (both lower case).
bool Said(const std::string &text, const std::string &name) {
  if (name.empty()) {
    return false;
  }
  for (std::size_t at = text.find(name); at != std::string::npos; at = text.find(name, at + 1)) {
    const std::size_t end = at + name.size();
    if ((at == 0 || !WordChar(text[at - 1])) && (end == text.size() || !WordChar(text[end]))) {
      return true;
    }
  }
  return false;
}

std::string Text(const json &j, const char *key) {
  const auto it = j.find(key);
  return it != j.end() && it->is_string() ? it->get<std::string>() : std::string();
}

// At most `cap` bytes, cut after a whole line.
std::string Capped(const std::string &s, std::size_t cap) {
  if (s.size() <= cap) {
    return s;
  }
  const std::size_t eol = s.rfind('\n', cap);
  return s.substr(0, eol == std::string::npos ? cap : eol);
}

}  // namespace

std::optional<std::int64_t> SaidPrNumber(const std::string &said) {
  const std::string s = Lower(said);
  for (const std::string_view lead :
       {"pull request number ", "pull request ", "pr number ", "pr ", "pr#", "#"}) {
    for (std::size_t at = s.find(lead); at != std::string::npos; at = s.find(lead, at + 1)) {
      if (lead.front() != '#' && at > 0 && WordChar(s[at - 1])) {
        continue;  // "upr 12", "sprint 5"
      }
      const std::size_t from = at + lead.size();
      std::int64_t n = 0;
      const auto [end, ec] = std::from_chars(s.data() + from, s.data() + s.size(), n);
      const bool whole =
          end == s.data() + s.size() || std::isalnum(static_cast<unsigned char>(*end)) == 0;
      if (ec == std::errc() && whole && n > 0) {
        return n;
      }
    }
  }
  return std::nullopt;
}

GitHub::GitHub(std::shared_ptr<http::Client> http, std::string token, std::string base_url)
    : http_(std::move(http)), token_(std::move(token)), base_url_(std::move(base_url)) {}

std::expected<json, std::string> GitHub::Get(const std::string &path) {
  const http::Request request{.url = base_url_ + path,
                              .headers = {{"authorization", "Bearer " + token_},
                                          {"accept", "application/vnd.github+json"},
                                          {"x-github-api-version", "2022-11-28"},
                                          {"user-agent", "micnote-cli"}},
                              .body = {},
                              .timeout = std::chrono::seconds(30),
                              .method = "GET"};
  const auto r = http_->Post(request, {});
  if (!r) {
    return std::unexpected(std::string("can't reach GitHub: ") + http::ToString(r.error()));
  }
  json body = json::parse(r->body, nullptr, false);
  if (r->status != 200) {
    const std::string message = body.is_object() ? Text(body, "message") : std::string();
    return std::unexpected("GitHub said " + std::to_string(r->status) +
                           (message.empty() ? "" : ": " + message));
  }
  if (body.is_discarded()) {
    return std::unexpected(std::string("GitHub's answer isn't JSON"));
  }
  return body;
}

void GitHub::Note(const std::string &error) {
  const std::scoped_lock lock(mu_);
  if (error_.empty()) {
    error_ = error;
  }
}

std::string GitHub::TakeError() {
  const std::scoped_lock lock(mu_);
  return std::exchange(error_, {});
}

std::expected<json, std::string> GitHub::Repos() {
  {
    const std::scoped_lock lock(mu_);
    if (repos_) {
      return *repos_;
    }
  }
  auto got = Get("/user/repos?per_page=100&sort=pushed");
  if (!got) {
    return std::unexpected(got.error());
  }
  json out = json::array();
  if (got->is_array()) {
    for (const json &r : *got) {
      if (r.is_object() && !Text(r, "full_name").empty()) {
        out.push_back(
            {{"full_name", Text(r, "full_name")}, {"description", Text(r, "description")}});
      }
    }
  }
  const std::scoped_lock lock(mu_);
  repos_ = out;
  return out;
}

std::expected<json, std::string> GitHub::PullRequest(const std::string &repo, std::int64_t number) {
  const std::string base = "/repos/" + repo + "/pulls/" + std::to_string(number);
  const auto pr = Get(base);
  if (!pr) {
    return std::unexpected(pr.error());
  }
  const auto files = Get(base + "/files?per_page=100");
  if (!files) {
    return std::unexpected(files.error());
  }
  const auto sub = [](const json &j, const char *key, const char *field) {
    const auto it = j.find(key);
    return it != j.end() && it->is_object() ? Text(*it, field) : std::string();
  };
  json out = {{"repo", repo},
              {"number", number},
              {"title", Text(*pr, "title")},
              {"author", sub(*pr, "user", "login")},
              {"base", sub(*pr, "base", "ref")},
              {"head", sub(*pr, "head", "ref")},
              {"state", Text(*pr, "state")},
              {"description", Capped(Text(*pr, "body"), kMaxDescription)},
              {"files", json::array()}};
  if (files->is_array()) {
    for (const json &f : *files) {
      if (out["files"].size() == kMaxFiles) {
        break;
      }
      if (!f.is_object() || Text(f, "filename").empty()) {
        continue;
      }
      json file = {{"path", Text(f, "filename")}, {"status", Text(f, "status")}};
      if (f.contains("patch") && f["patch"].is_string()) {
        file["patch"] = Capped(f["patch"].get<std::string>(), kMaxPatch);
      }
      out["files"].push_back(std::move(file));
    }
  }
  return out;
}

json GitHub::Context(const planner::Item &item, json local) {
  if (item.intent == nullptr || item.intent->connector != "github") {
    return local;
  }
  const auto &wants = item.intent->context_fetchers;
  const auto wanted = [&](const char *f) { return std::ranges::find(wants, f) != wants.end(); };
  if (!local.contains("repos") || !local["repos"].is_array()) {
    local["repos"] = json::array();
  }
  if (wanted("github.repos")) {
    if (const auto repos = Repos(); !repos) {
      Note(repos.error());
    } else {
      std::set<std::string> known;
      for (const json &r : local["repos"]) {
        known.insert(Lower(Text(r, "full_name")));
      }
      for (const json &r : *repos) {
        if (known.insert(Lower(Text(r, "full_name"))).second) {
          local["repos"].push_back(r);
        }
      }
    }
  }
  const auto number = SaidPrNumber(item.said);
  if (!wanted("github.pr") || !number) {
    return local;
  }
  // The one repository named, in full or by its own name.
  const std::string said = Lower(item.said);
  std::vector<std::string> named;
  for (const json &r : local["repos"]) {
    const std::string full = Text(r, "full_name");
    const std::string lower = Lower(full);
    if (Said(said, lower) || Said(said, lower.substr(lower.find('/') + 1))) {
      named.push_back(full);
    }
  }
  if (named.size() != 1) {
    return local;
  }
  if (const auto pr = PullRequest(named.front(), *number); !pr) {
    Note(pr.error());
  } else {
    local["pr"] = *pr;
  }
  return local;
}

// GCOVR_EXCL_BR_STOP

}  // namespace micnote::cli
