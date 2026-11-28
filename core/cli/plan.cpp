// `micnote-cli plan`: splits a stored recording's transcript into items and
// drafts their actions, on the store's job queue (as the app does it), then
// prints them. Nothing is sent or changed: drafts only.
#include <algorithm>
#include <array>
#include <charconv>
#include <ctime>
#include <filesystem>
#include <format>
#include <fstream>
#include <map>
#include <string>

#include "local.hpp"
#include "models.hpp"
#include <nlohmann/json.hpp>
#if defined(MICNOTE_HAVE_LLM)
#include "planner/llm/llama_backend.hpp"
#endif
#if defined(MICNOTE_HAVE_HTTPS)
#include "http/https_client.hpp"
#endif

namespace micnote::cli {

namespace {

namespace fs = std::filesystem;
using nlohmann::json;

std::string Trimmed(std::string_view s) {
  constexpr std::string_view kSpace = " \t\r";
  const auto a = s.find_first_not_of(kSpace);
  if (a == std::string_view::npos) {
    return {};
  }
  return std::string(s.substr(a, s.find_last_not_of(kSpace) - a + 1));
}

// `text` split at each `at`, trimmed, without empty parts.
// GCOVR_EXCL_BR_START: gcc's exception cleanup of the strings.
std::vector<std::string> Parts(std::string_view text, char at) {
  std::vector<std::string> out;
  while (!text.empty()) {
    const auto end = std::min(text.find(at), text.size());
    std::string part = Trimmed(text.substr(0, end));
    if (!part.empty()) {
      out.push_back(std::move(part));
    }
    text.remove_prefix(std::min(end + 1, text.size()));
  }
  return out;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup
// GCOVR_EXCL_BR_STOP

// The file's lines, without blank ones and # comments; none if it isn't there.
std::vector<std::string> FileLines(const fs::path &path) {
  std::vector<std::string> out;
  std::ifstream in(path);
  for (std::string line; std::getline(in, line);) {
    if (std::string t = Trimmed(line); !t.empty() && t.front() != '#') {
      out.push_back(std::move(t));
    }
  }
  return out;
}

}  // namespace

json LocalContext(const fs::path &dir) {
  // GCOVR_EXCL_BR_START: gcc's exception cleanup of the json temporaries.
  json contacts = json::array();
  for (const std::string &line : FileLines(dir / "contacts.csv")) {
    const auto fields = Parts(line, ',');
    if (fields.size() >= 2) {
      contacts.push_back({{"name", fields[0]}, {"emails", Parts(fields[1], ';')}});
    }
  }
  json repos = json::array();
  for (const std::string &line : FileLines(dir / "repos.txt")) {
    repos.push_back({{"full_name", line}});
  }
  return json{{"contacts", std::move(contacts)}, {"repos", std::move(repos)}};
  // GCOVR_EXCL_BR_STOP
}

int LocalUtcOffset(std::int64_t unix_ms) {
  const auto t = static_cast<std::time_t>(unix_ms / 1000);
  std::tm utc{};
  std::tm local{};
#if defined(_WIN32)
  const bool ok = gmtime_s(&utc, &t) == 0 && localtime_s(&local, &t) == 0;
#else
  const bool ok =
      gmtime_r(&t, &utc) != nullptr && localtime_r(&t, &local) != nullptr;  // GCOVR_EXCL_BR_LINE
#endif
  if (!ok) {   // GCOVR_EXCL_BR_LINE: only for a time the C library can't represent
    return 0;  // GCOVR_EXCL_LINE
  }
  // The two differ by less than a day, so the sign of the day's difference
  // is enough (new year included).
  int days = local.tm_yday - utc.tm_yday;
  if (local.tm_year != utc.tm_year) {  // GCOVR_EXCL_BR_LINE: needs a time zone and new year
    days = local.tm_year > utc.tm_year ? 1 : -1;  // GCOVR_EXCL_LINE
  }
  return (days * 1440) + ((local.tm_hour - utc.tm_hour) * 60) + local.tm_min - utc.tm_min;
}

std::expected<jobs::LlmFactory, int> CliLlm(const std::string *model, const Env &env) {
  if (env.llm) {
    return env.llm;
  }
#if defined(MICNOTE_HAVE_LLM)
  // Without --llm, the registry's default for this machine, if it's here.
  std::string path = model != nullptr ? *model : std::string();
  if (model == nullptr) {
    const auto reg = env.manifest_json.empty() ? models::Registry::Builtin()
                                               : models::Registry::Parse(env.manifest_json);
    const models::Model *m = reg ? reg->Default(models::Kind::kLlm, CliDevice(env)) : nullptr;
    if (m == nullptr) {
      *env.err << "micnote-cli: no language model suits this machine; pass --llm MODEL.gguf\n";
      return std::unexpected(2);
    }
    if (models::Check(*m, env.models_dir) != models::FileState::kPresent) {
      *env.err << std::format(
          "micnote-cli: the language model {} isn't in {} (`micnote-cli models list` says where "
          "to get it), or pass --llm MODEL.gguf\n",
          m->id, env.models_dir.string());
      return std::unexpected(2);
    }
    path = (env.models_dir / m->file).string();
  }
  auto loaded = planner::LlamaLlm::Load(path);
  if (!loaded) {
    *env.err << std::format("micnote-cli: can't load {}\n", path);
    return std::unexpected(1);
  }
  std::shared_ptr<planner::Llm> llm = std::move(*loaded);
  return [llm] { return std::expected<std::shared_ptr<planner::Llm>, planner::LlmError>(llm); };
#else
  static_cast<void>(model);
  *env.err << "micnote-cli: this build has no language model\n";
  return std::unexpected(1);
#endif
}

std::shared_ptr<http::Client> CliHttp(const Env &env) {
  if (env.http) {
    return env.http;
  }
#if defined(MICNOTE_HAVE_HTTPS)
  return std::make_shared<http::CurlClient>();  // GCOVR_EXCL_LINE: not in tests
#else
  return nullptr;
#endif
}

std::shared_ptr<GitHub> SetLookups(api::ContextOptions &options, const Env &env) {
  const fs::path dir = env.default_key.parent_path();
  auto http = env.github_token.empty() ? nullptr : CliHttp(env);
  std::shared_ptr<GitHub> github;
  if (http) {
    github = env.github_base_url.empty()
                 ? std::make_shared<GitHub>(http, env.github_token)
                 : std::make_shared<GitHub>(http, env.github_token, env.github_base_url);
  }
  // GCOVR_EXCL_BR_START: both sides run (cli_test.cpp); the rest is gcc's
  // exception cleanup of the json.
  options.fetch = [dir, github](const planner::Item &item) {
    json local = LocalContext(dir);
    return github ? github->Context(item, std::move(local)) : local;
  };
  // GCOVR_EXCL_BR_STOP
  options.utc_offset = LocalUtcOffset;
  return github;
}

std::shared_ptr<GitHub> SetPlanner(api::ContextOptions &options, jobs::LlmFactory llm,
                                   const Env &env) {
  options.llm = std::move(llm);
  return SetLookups(options, env);
}

void ReportLookups(GitHub *github, const Env &env) {
  if (github != nullptr) {
    if (const std::string why = github->TakeError(); !why.empty()) {
      *env.err << std::format("micnote-cli: GitHub lookups: {} (using repos.txt only)\n", why);
    }
  }
}

int Plan(std::span<const std::string_view> args, const Env &env) {
  std::map<std::string, std::string, std::less<>> opts;
  constexpr std::array<std::string_view, 5> kOptions = {"--recording", "--action", "--change",
                                                        "--data", "--llm"};
  for (std::size_t i = 1; i < args.size(); i += 2) {
    const bool known = std::ranges::find(kOptions, args[i]) != kOptions.end();
    if (!known || i + 1 == args.size() || !opts.emplace(args[i], args[i + 1]).second) {
      *env.err << "usage:\n" << kPlanUsage;
      return 2;
    }
  }
  // A recording to plan, or an action to redo with --change: one or the other.
  const bool redo = opts.contains("--action");
  const auto change = opts.find("--change");
  if (redo == opts.contains("--recording") || redo != (change != opts.end()) ||
      (redo && change->second.empty())) {
    *env.err << "usage:\n" << kPlanUsage;
    return 2;
  }
  std::int64_t id = 0;
  const std::string target = opts[redo ? "--action" : "--recording"];
  const auto [ptr, ec] = std::from_chars(target.data(), target.data() + target.size(), id);
  if (ec != std::errc() || ptr != target.data() + target.size()) {
    *env.err << "usage:\n" << kPlanUsage;
    return 2;
  }
  const auto model = opts.find("--llm");
  auto llm = CliLlm(model != opts.end() ? &model->second : nullptr, env);
  if (!llm) {
    return llm.error();
  }
  api::ContextOptions options;
  const auto github = SetPlanner(options, std::move(*llm), env);
  EventInbox inbox;
  const auto data = opts.find("--data");
  auto ctx = OpenStore(env, data != opts.end() ? fs::path(data->second) : fs::path(),
                       std::move(options), &EventInbox::Callback, &inbox);
  if (!ctx) {
    return ctx.error();
  }
  if (redo) {
    const json params = {{"action", id}, {"instruction", change->second}};  // GCOVR_EXCL_BR_LINE
    const bool done = RunJob(**ctx, inbox, "planner.redraft@1", params, "redoing the draft", env);
    ReportLookups(github.get(), env);
    if (!done) {
      return 1;
    }
    const json which = {{"id", id}};  // GCOVR_EXCL_BR_LINE: json
    const json got = json::parse((*ctx)->Call("actions.get@1", which.dump()).json);
    PrintAction(got, env);
    return 0;
  }
  const json params = {{"recording", id}};  // GCOVR_EXCL_BR_LINE: json
  const bool done = RunJob(**ctx, inbox, "planner.plan@1", params, "planning", env);
  ReportLookups(github.get(), env);
  if (!done) {
    return 1;
  }
  return PrintActions(**ctx, id, env) ? 0 : 1;  // GCOVR_EXCL_BR_LINE: db actions tests 1
}

}  // namespace micnote::cli
