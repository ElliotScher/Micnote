// The lookups the app answers, with the app played by a thread here.
#include "api/lookups.hpp"

#include <gtest/gtest.h>

#include <chrono>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "planner/schema_registry.hpp"

namespace {

using micnote::api::HostLookups;
using nlohmann::json;
using namespace std::chrono_literals;

class LookupsTest : public ::testing::Test {
 public:
  LookupsTest() {
    item_.kind = "todo";
    item_.text = "Email Jeff";
    item_.said = "email jeff about the budget";
    item_.intent = registry_.Find("email", "send_email");  // contacts.lookup, email.accounts
  }
  LookupsTest(const LookupsTest &) = delete;
  LookupsTest &operator=(const LookupsTest &) = delete;
  LookupsTest(LookupsTest &&) = delete;
  LookupsTest &operator=(LookupsTest &&) = delete;
  ~LookupsTest() override {
    for (auto &t : app_) {
      t.join();
    }
  }

 protected:
  // Each event goes to `answer`, as the app would see it.
  HostLookups Make(std::function<void(const json &)> answer, std::chrono::milliseconds timeout) {
    return {[this, answer = std::move(answer)](const std::string &e) {
              const json event = json::parse(e);
              {
                const std::scoped_lock lock(mu_);
                events_.push_back(event);
              }
              answer(event);
            },
            timeout};
  }

  // NOLINTBEGIN(cppcoreguidelines-non-private-member-variables-in-classes): test fixture state
  micnote::planner::SchemaRegistry registry_ = micnote::planner::SchemaRegistry::Builtin().value();
  micnote::planner::Item item_;
  std::mutex mu_;
  std::vector<json> events_;
  std::vector<std::thread> app_;  // answers come from another thread, as from the app
  // NOLINTEND(cppcoreguidelines-non-private-member-variables-in-classes)
};

TEST_F(LookupsTest, AsksWhatTheAppAnswers) {
  HostLookups *self = nullptr;
  auto lookups = Make(
      [&](const json &e) {
        const auto req = e["req"].get<std::uint64_t>();
        const json result = e["fetcher"] == "contacts.lookup"
                                ? json::parse(R"([{"name":"Jeff","emails":["jeff@example.com"]}])")
                                : json::parse(R"([{"id":"work","address":"me@work.example"}])");
        app_.emplace_back([self, req, result] { EXPECT_TRUE(self->Answer(req, result)); });
      },
      5s);
  self = &lookups;
  // Nothing answered yet: nothing asked.
  EXPECT_EQ(lookups.Fetch(item_), json::object());
  EXPECT_TRUE(events_.empty());
  EXPECT_EQ(lookups.SetAnswered({"contacts.lookup", "email.accounts", "github.pr"}), "");
  EXPECT_EQ(lookups.Answered().size(), 3U);
  const json context = lookups.Fetch(item_);
  EXPECT_EQ(context["contacts"][0]["name"], "Jeff");
  EXPECT_EQ(context["accounts"][0]["id"], "work");
  ASSERT_EQ(events_.size(), 2U) << "github.pr isn't one of this action's";
  EXPECT_EQ(events_[0]["type"], "planner.fetch");
  EXPECT_EQ(events_[0]["fetcher"], "contacts.lookup");
  EXPECT_EQ(events_[0]["item"]["said"], "email jeff about the budget");
  EXPECT_NE(events_[0]["req"], events_[1]["req"]);
  // A note asks nothing.
  micnote::planner::Item note;
  EXPECT_EQ(lookups.Fetch(note), json::object());
}

TEST_F(LookupsTest, Refusals) {
  auto lookups = Make([](const json &) {}, 50ms);
  EXPECT_EQ(lookups.SetAnswered({"contacts.lookup", "email.send"}), "no lookup \"email.send\"");
  EXPECT_TRUE(lookups.Answered().empty()) << "unchanged";
  EXPECT_FALSE(lookups.Answer(1, json::array())) << "nothing waiting";
  EXPECT_EQ(micnote::api::ContextKey("github.pr"), "pr");
  EXPECT_EQ(micnote::api::ContextKey("x"), "");
}

TEST_F(LookupsTest, NoAnswerInTime) {
  std::uint64_t asked = 0;
  auto lookups = Make([&](const json &e) { asked = e["req"].get<std::uint64_t>(); }, 30ms);
  ASSERT_EQ(lookups.SetAnswered({"contacts.lookup"}), "");
  const auto start = std::chrono::steady_clock::now();
  EXPECT_EQ(lookups.Fetch(item_), json::object());
  EXPECT_GE(std::chrono::steady_clock::now() - start, 30ms);
  EXPECT_FALSE(lookups.Answer(asked, json::array())) << "too late";
}

TEST_F(LookupsTest, ErrorsAndWrongShapes) {
  HostLookups *self = nullptr;
  int n = 0;
  auto lookups = Make(
      [&](const json &e) {
        const auto req = e["req"].get<std::uint64_t>();
        // The first: the app couldn't; the second: not a list.
        const std::optional<json> r =
            n++ == 0 ? std::nullopt : std::optional<json>(json{{"name", "Jeff"}});
        EXPECT_TRUE(self->Answer(req, r));
        EXPECT_FALSE(self->Answer(req, json::array())) << "answered once";
      },
      5s);
  self = &lookups;
  ASSERT_EQ(lookups.SetAnswered({"contacts.lookup", "email.accounts"}), "");
  EXPECT_EQ(lookups.Fetch(item_), json::object());
  // github.pr wants an object.
  item_.intent = registry_.Find("github", "review_pr");
  ASSERT_EQ(lookups.SetAnswered({"github.pr", "github.repos"}), "");
  n = 0;
  auto shaped = Make(
      [&](const json &e) {
        const auto req = e["req"].get<std::uint64_t>();
        EXPECT_TRUE(
            self->Answer(req, e["fetcher"] == "github.pr" ? json{{"number", 7}} : json::array()));
      },
      5s);
  self = &shaped;
  ASSERT_EQ(shaped.SetAnswered({"github.pr", "github.repos"}), "");
  const json c = shaped.Fetch(item_);
  EXPECT_EQ(c["pr"]["number"], 7);
  EXPECT_TRUE(c["repos"].empty());
}

TEST_F(LookupsTest, ClosingWakesAWaitingJob) {
  auto lookups = Make([](const json &) {}, 10s);
  ASSERT_EQ(lookups.SetAnswered({"contacts.lookup"}), "");
  std::thread closer([&] {
    std::this_thread::sleep_for(50ms);
    lookups.Close();
  });
  const auto start = std::chrono::steady_clock::now();
  EXPECT_EQ(lookups.Fetch(item_), json::object());
  EXPECT_LT(std::chrono::steady_clock::now() - start, 5s);
  closer.join();
  EXPECT_EQ(lookups.Fetch(item_), json::object()) << "closed: nothing more is asked";
}

}  // namespace
