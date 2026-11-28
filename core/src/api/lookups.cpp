#include "api/lookups.hpp"

#include <algorithm>
#include <array>
#include <string_view>
#include <utility>

namespace micnote::api {

namespace {

using nlohmann::json;

struct Slot {
  std::string_view fetcher;
  std::string_view key;
  bool object;  // github.pr is one pull request; the rest are lists
};

constexpr std::array<Slot, 5> kSlots = {
    {{.fetcher = "contacts.lookup", .key = "contacts", .object = false},
     {.fetcher = "email.accounts", .key = "accounts", .object = false},
     {.fetcher = "github.repos", .key = "repos", .object = false},
     {.fetcher = "github.pr", .key = "pr", .object = true},
     {.fetcher = "calendar.free_busy", .key = "busy", .object = false}}};

const Slot *Find(std::string_view fetcher) {
  // A loop, not std::ranges::find: its iterator is a pointer with some
  // standard libraries and a class with others (MSVC's).
  for (const Slot &s : kSlots) {
    if (s.fetcher == fetcher) {
      return &s;
    }
  }
  return nullptr;
}

}  // namespace

// GCOVR_EXCL_BR_START: what gcov reports uncovered here is gcc's exception
// cleanup for strings and json; lookups_test.cpp has a case for each rule.

std::string ContextKey(const std::string &fetcher) {
  const Slot *s = Find(fetcher);
  return s != nullptr ? std::string(s->key) : std::string();
}

HostLookups::HostLookups(std::function<void(const std::string &)> emit,
                         std::chrono::milliseconds timeout)
    : emit_(std::move(emit)), timeout_(timeout) {}

std::string HostLookups::SetAnswered(const std::vector<std::string> &fetchers) {
  for (const std::string &f : fetchers) {
    if (Find(f) == nullptr) {
      return "no lookup \"" + f + "\"";
    }
  }
  const std::scoped_lock lock(mu_);
  answered_ = {fetchers.begin(), fetchers.end()};
  return {};
}

std::set<std::string> HostLookups::Answered() const {
  const std::scoped_lock lock(mu_);
  return answered_;
}

json HostLookups::Fetch(const planner::Item &item) {
  json context = json::object();
  if (item.intent == nullptr) {
    return context;
  }
  // Ask everything first, then wait for it all, with one deadline.
  std::vector<std::pair<std::uint64_t, const Slot *>> asked;
  {
    const std::scoped_lock lock(mu_);
    if (closed_) {
      return context;
    }
    for (const std::string &f : item.intent->context_fetchers) {
      if (answered_.contains(f)) {
        const std::uint64_t req = next_++;
        waiting_.insert(req);
        asked.emplace_back(req, Find(f));
      }
    }
  }
  for (const auto &[req, slot] : asked) {
    emit_(json{{"type", "planner.fetch"},
               {"req", req},
               {"fetcher", slot->fetcher},
               {"item", {{"kind", item.kind}, {"text", item.text}, {"said", item.said}}}}
              .dump(-1, ' ', false, json::error_handler_t::replace));
  }
  std::unique_lock lock(mu_);
  const auto all_in = [&] {
    return closed_ ||
           std::ranges::all_of(asked, [&](const auto &a) { return answers_.contains(a.first); });
  };
  cv_.wait_for(lock, timeout_, all_in);
  for (const auto &[req, slot] : asked) {
    waiting_.erase(req);
    const auto it = answers_.find(req);
    if (it == answers_.end()) {
      continue;  // no answer in time
    }
    const std::optional<json> result = std::move(it->second);
    answers_.erase(it);
    if (result && (slot->object ? result->is_object() : result->is_array())) {
      context[std::string(slot->key)] = *result;
    }
  }
  return context;
}

bool HostLookups::Answer(std::uint64_t req, std::optional<json> result) {
  {
    const std::scoped_lock lock(mu_);
    if (!waiting_.contains(req) || answers_.contains(req)) {
      return false;
    }
    answers_.emplace(req, std::move(result));
  }
  cv_.notify_all();
  return true;
}

void HostLookups::Close() {
  {
    const std::scoped_lock lock(mu_);
    closed_ = true;
  }
  cv_.notify_all();
}

// GCOVR_EXCL_BR_STOP

}  // namespace micnote::api
