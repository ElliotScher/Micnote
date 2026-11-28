// The lookups the app answers (stage 3 §4.7): what the planner may know
// about an item, from the phone's or computer's contacts, the user's email
// accounts, GitHub with the app's token, and so on.
// - The app says which it answers (planner.lookups@1); nothing else is
//   asked, so an app that answers none never makes the planner wait.
// - While planning, for each of an item's lookups the app answers, the core
//   emits {"type":"planner.fetch","req":N,"fetcher":"contacts.lookup",
//   "item":{"kind","text","said"}}, all at once, and waits up to a timeout.
// - The app answers with planner.fetch_result@1 {"req":N,"result":...} (or
//   {"req":N,"error":"..."}). A late answer is refused as unknown.
// Lookups are read-only by design: nothing here can make the app change
// anything. Results go into the context under fixed keys, and only of the
// shape each expects (a list, or for github.pr an object).
#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "planner/planner.hpp"
#include <nlohmann/json.hpp>

namespace micnote::api {

class HostLookups {
 public:
  HostLookups(std::function<void(const std::string &event_json)> emit,
              std::chrono::milliseconds timeout);

  // The lookups the app answers, replacing earlier ones; an error message
  // (and no change) if one isn't a lookup the planner knows.
  std::string SetAnswered(const std::vector<std::string> &fetchers);
  [[nodiscard]] std::set<std::string> Answered() const;

  // Asks for the item's lookups the app answers and waits for them; {}
  // with nothing to ask. Blocks: call it on a job's thread, never with the
  // database held, since answering takes a call into the core.
  nlohmann::json Fetch(const planner::Item &item);

  // An answer (nullopt: the app couldn't look it up). False if `req` isn't
  // waiting.
  bool Answer(std::uint64_t req, std::optional<nlohmann::json> result);

  // Wakes every Fetch and makes later ones return at once (shutting down).
  void Close();

 private:
  std::function<void(const std::string &)> emit_;
  std::chrono::milliseconds timeout_;
  mutable std::mutex mu_;
  std::condition_variable cv_;
  std::set<std::string> answered_;
  std::uint64_t next_ = 1;
  // Requests waiting for an answer, and the answers that came.
  std::set<std::uint64_t> waiting_;
  std::map<std::uint64_t, std::optional<nlohmann::json>> answers_;
  bool closed_ = false;
};

// Where a lookup's result goes in the context: "contacts" for
// contacts.lookup, and so on. Empty for an unknown lookup.
std::string ContextKey(const std::string &fetcher);

}  // namespace micnote::api
