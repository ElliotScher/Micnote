// The CLI's GitHub lookups, against scripted answers: never the real GitHub.
#include "github.hpp"

#include <gtest/gtest.h>

#include <map>
#include <string>
#include <vector>

#include "planner/schema_registry.hpp"

namespace {

namespace http = micnote::http;
using micnote::cli::GitHub;
using micnote::cli::SaidPrNumber;
using nlohmann::json;

class MockGitHub final : public http::Client {
 public:
  std::expected<http::Response, http::Error> Post(const http::Request &request,
                                                  const std::function<bool()> & /*go*/) override {
    sent.push_back(request);
    const std::string path = request.url.substr(request.url.find('/', 8));
    const auto it = routes.find(path);
    if (it == routes.end()) {
      return std::unexpected(http::Error::kConnect);
    }
    return it->second;
  }
  void Route(const std::string &path, long status, std::string body) {
    routes[path] = http::Response{.status = status, .headers = {}, .body = std::move(body)};
  }

  std::map<std::string, http::Response> routes;
  std::vector<http::Request> sent;
};

std::string Header(const http::Request &r, const std::string &name) {
  for (const auto &[k, v] : r.headers) {
    if (k == name) {
      return v;
    }
  }
  return "(none)";
}

constexpr const char *kRepos = "/user/repos?per_page=100&sort=pushed";

TEST(GitHub, PullRequestNumbers) {
  EXPECT_EQ(SaidPrNumber("review PR 12 on micnote"), 12);
  EXPECT_EQ(SaidPrNumber("look at pull request 7."), 7);
  EXPECT_EQ(SaidPrNumber("Pull request number 31 please"), 31);
  EXPECT_EQ(SaidPrNumber("PR number 3"), 3);
  EXPECT_EQ(SaidPrNumber("the fix in #45, today"), 45);
  EXPECT_EQ(SaidPrNumber("pr#9"), 9);
  for (const char *none :
       {"sprint 5", "upr 12", "PR 12a", "PR 0", "PR -3", "no number", "#", "pr"}) {
    EXPECT_FALSE(SaidPrNumber(none)) << none;
  }
}

TEST(GitHub, Repos) {
  const auto mock = std::make_shared<MockGitHub>();
  GitHub gh(mock, "tok", "http://github.mock");
  mock->Route(kRepos, 200,
              R"([{"full_name":"me/micnote","description":"puck"},{"full_name":""},3,
                  {"full_name":"me/budget","description":null}])");
  const auto repos = gh.Repos();
  ASSERT_TRUE(repos) << repos.error();
  EXPECT_EQ(*repos, json::parse(R"([{"full_name":"me/micnote","description":"puck"},
                                    {"full_name":"me/budget","description":""}])"));
  ASSERT_EQ(mock->sent.size(), 1U);
  const http::Request &r = mock->sent[0];
  EXPECT_EQ(r.method, "GET");
  EXPECT_EQ(r.url, std::string("http://github.mock") + kRepos);
  EXPECT_EQ(Header(r, "authorization"), "Bearer tok");
  EXPECT_EQ(Header(r, "accept"), "application/vnd.github+json");
  EXPECT_EQ(Header(r, "x-github-api-version"), "2022-11-28");
  EXPECT_EQ(Header(r, "user-agent"), "micnote-cli");
  EXPECT_TRUE(gh.Repos());
  EXPECT_EQ(mock->sent.size(), 1U) << "asked once";

  {
    const auto m = std::make_shared<MockGitHub>();
    GitHub g(m, "tok");
    m->Route(kRepos, 200, "{}");
    EXPECT_EQ(g.Repos().value(), json::array()) << "not a list: none";
    EXPECT_EQ(m->sent[0].url, std::string("https://api.github.com") + kRepos);
  }
  {
    const auto m = std::make_shared<MockGitHub>();
    GitHub g(m, "tok");
    EXPECT_EQ(g.Repos().error(), "can't reach GitHub: no connection");
    m->Route(kRepos, 401, R"({"message":"Bad credentials"})");
    EXPECT_EQ(g.Repos().error(), "GitHub said 401: Bad credentials");
    m->Route(kRepos, 500, "<html>");
    EXPECT_EQ(g.Repos().error(), "GitHub said 500");
    m->Route(kRepos, 403, R"({"other":1})");
    EXPECT_EQ(g.Repos().error(), "GitHub said 403");
    m->Route(kRepos, 200, "<html>");
    EXPECT_EQ(g.Repos().error(), "GitHub's answer isn't JSON");
  }
}

TEST(GitHub, PullRequest) {
  const auto mock = std::make_shared<MockGitHub>();
  GitHub gh(mock, "tok", "http://github.mock");
  const std::string description = "line one\n" + std::string(3000, 'x');
  json files = json::array();
  files.push_back(
      {{"filename", "a.cpp"}, {"status", "modified"}, {"patch", "@@ -1 +1 @@\n-a\n+b"}});
  files.push_back(
      {{"filename", "big.cpp"}, {"status", "added"}, {"patch", std::string(9000, 'y')}});
  files.push_back({{"filename", "logo.png"}, {"status", "added"}});
  files.push_back({{"status", "removed"}});
  files.push_back(7);
  files.push_back({{"filename", "p"}, {"patch", 4}});
  for (int i = 0; i < 60; ++i) {
    files.push_back({{"filename", "f" + std::to_string(i)}, {"status", "modified"}});
  }
  mock->Route("/repos/me/micnote/pulls/12", 200,
              json{{"title", "Fix pairing"},
                   {"user", {{"login", "ann"}}},
                   {"base", {{"ref", "main"}}},
                   {"head", "not an object"},
                   {"state", "open"},
                   {"body", description}}
                  .dump());
  mock->Route("/repos/me/micnote/pulls/12/files?per_page=100", 200, files.dump());
  const auto pr = gh.PullRequest("me/micnote", 12);
  ASSERT_TRUE(pr) << pr.error();
  EXPECT_EQ((*pr)["title"], "Fix pairing");
  EXPECT_EQ((*pr)["author"], "ann");
  EXPECT_EQ((*pr)["base"], "main");
  EXPECT_EQ((*pr)["head"], "");
  EXPECT_EQ((*pr)["description"], "line one") << "cut after a whole line";
  const json &got = (*pr)["files"];
  ASSERT_EQ(got.size(), micnote::cli::kMaxFiles);
  EXPECT_EQ(got[0]["patch"], "@@ -1 +1 @@\n-a\n+b");
  EXPECT_EQ(got[1]["patch"].get<std::string>().size(), micnote::cli::kMaxPatch)
      << "no line break to cut at: cut at the limit";
  EXPECT_FALSE(got[2].contains("patch"));
  EXPECT_EQ(got[3]["path"], "p");
  EXPECT_FALSE(got[3].contains("patch"));

  mock->Route("/repos/me/micnote/pulls/12/files?per_page=100", 200, "{}");
  EXPECT_TRUE(gh.PullRequest("me/micnote", 12)->at("files").empty());
  mock->routes.erase("/repos/me/micnote/pulls/12/files?per_page=100");
  EXPECT_FALSE(gh.PullRequest("me/micnote", 12));
  EXPECT_FALSE(gh.PullRequest("me/micnote", 13));
}

TEST(GitHub, Context) {
  const auto registry = micnote::planner::SchemaRegistry::Builtin().value();
  const auto mock = std::make_shared<MockGitHub>();
  GitHub gh(mock, "tok", "http://github.mock");
  mock->Route(kRepos, 200, R"([{"full_name":"me/micnote"},{"full_name":"Me/Budget"}])");
  mock->Route("/repos/me/micnote/pulls/12", 200, R"({"title":"T"})");
  mock->Route("/repos/me/micnote/pulls/12/files?per_page=100", 200, "[]");
  const json local = {{"contacts", json::array()}, {"repos", {{{"full_name", "me/budget"}}}}};
  micnote::planner::Item item;

  // Not a GitHub action: nothing asked.
  EXPECT_EQ(gh.Context(item, local), local);
  item.intent = registry.Find("email", "send_email");
  EXPECT_EQ(gh.Context(item, local), local);
  EXPECT_TRUE(mock->sent.empty());

  // An issue: the repositories, merged.
  item.intent = registry.Find("github", "create_issue");
  item.said = "file an issue on micnote about PR 12";
  json c = gh.Context(item, local);
  EXPECT_EQ(c["repos"].size(), 2U) << c;
  EXPECT_FALSE(c.contains("pr")) << "an issue doesn't look pull requests up";
  EXPECT_TRUE(gh.Context(item, json::object())["repos"].is_array());

  // A review: the pull request in the one repository named.
  item.intent = registry.Find("github", "review_pr");
  item.said = "review PR 12 on micnote";
  c = gh.Context(item, local);
  ASSERT_TRUE(c.contains("pr")) << c;
  EXPECT_EQ(c["pr"]["repo"], "me/micnote");
  item.said = "review me/micnote PR 12";
  EXPECT_TRUE(gh.Context(item, local).contains("pr"));
  item.said = "review PR 12 on micnote or budget";
  EXPECT_FALSE(gh.Context(item, local).contains("pr")) << "two named";
  item.said = "review PR 12";
  EXPECT_FALSE(gh.Context(item, local).contains("pr")) << "none named";
  item.said = "review micnote's latest";
  EXPECT_FALSE(gh.Context(item, local).contains("pr")) << "no number";
  EXPECT_EQ(gh.TakeError(), "");

  // Names: at the start, inside a longer word, a repository without an
  // owner or without a name, and a "repos" that isn't a list.
  item.said = "micnote PR 12, review it";
  EXPECT_TRUE(gh.Context(item, local).contains("pr"));
  item.said = "review PR 12 on micnotes and my-micnote";
  EXPECT_FALSE(gh.Context(item, local).contains("pr"));
  const json odd = {{"repos", {{{"full_name", ""}}, {{"full_name", "solo"}}}}};
  item.said = "review solo PR 12";
  EXPECT_FALSE(gh.Context(item, odd).contains("pr")) << "solo has no pull request 12 here";
  EXPECT_EQ(gh.TakeError(), "can't reach GitHub: no connection");
  EXPECT_EQ(gh.Context(item, json{{"repos", "x"}})["repos"].size(), 2U);
  // A GitHub action that doesn't ask for repositories.
  micnote::planner::ActionType bare = *registry.Find("github", "review_pr");
  bare.context_fetchers = {"github.pr"};
  item.intent = &bare;
  item.said = "review PR 12 on budget";
  c = gh.Context(item, local);
  EXPECT_EQ(c["repos"], local["repos"]);
  EXPECT_FALSE(c.contains("pr")) << "me/budget has no pull request 12 here";
  EXPECT_EQ(gh.TakeError(), "can't reach GitHub: no connection");
  item.intent = registry.Find("github", "review_pr");

  // Failures are kept, the first one, for the command to report.
  item.said = "review PR 13 on micnote";
  EXPECT_FALSE(gh.Context(item, local).contains("pr"));
  item.said = "review PR 14 on micnote";
  static_cast<void>(gh.Context(item, local));
  EXPECT_EQ(gh.TakeError(), "can't reach GitHub: no connection");
  EXPECT_EQ(gh.TakeError(), "");
  GitHub offline(std::make_shared<MockGitHub>(), "tok");
  c = offline.Context(item, local);
  EXPECT_EQ(c["repos"], local["repos"]) << "repos.txt still counts";
  EXPECT_EQ(offline.TakeError(), "can't reach GitHub: no connection");
}

}  // namespace
