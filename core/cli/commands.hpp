// micnote-cli's commands, apart from main() so tests can run them against a
// fake puck: everything the outside world provides (output streams, opening
// a port, the clock, environment variables) comes in through Env.
#pragma once

#include <chrono>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <istream>
#include <memory>
#include <optional>
#include <ostream>
#include <span>
#include <string>
#include <string_view>

#include "http/http.hpp"
#include "jobs/plan_job.hpp"
#include "jobs/transcribe_job.hpp"
#include "models/registry.hpp"
#include "protocol/client.hpp"
#include "recording/reader.hpp"
#include "secrets/keychain.hpp"
#include "transport/transport.hpp"

namespace micnote::cli {

using Opener =
    std::function<std::expected<std::unique_ptr<transport::Transport>, transport::TransportError>(
        const std::string &path)>;

struct Env {
  std::ostream *out;  // never null
  std::ostream *err;  // never null
  Opener open;
  std::function<std::uint64_t()> now_unix_ms;
  // Where the host key lives unless --key says otherwise; empty if unknown.
  std::filesystem::path default_key;
  // Where models live unless --models says otherwise; empty if unknown.
  std::filesystem::path models_dir;
  // Tests: a manifest instead of the built-in one, and a device instead of
  // this machine.
  std::string manifest_json;
  std::optional<models::Device> device;
  // Where the store lives unless --data says otherwise; empty if unknown.
  std::filesystem::path data_dir;
  // run: whether the puck's port is there; the file's existence when empty.
  std::function<bool(const std::string &port)> port_present;
  // run, transcribe --recording: waits about this long; false once it's time
  // to stop (Ctrl-C). Those commands need it.
  std::function<bool(std::chrono::milliseconds)> wait;
  // run: the speech engine for new recordings. When empty, builds with
  // speech recognition use the registry's default model from models_dir.
  jobs::EngineFactory engine;
  // plan, run: the language model. When empty, builds with one take --llm.
  jobs::LlmFactory llm;
  // The OS keychain for secrets (keys.hpp); none: files only (tests).
  secrets::KeychainBackend *keychain = nullptr;
  // cloud key: where the key is read from (standard input).
  std::istream *in = nullptr;
  // cloud draft: how Claude is reached. When empty, builds with HTTPS use
  // libcurl; others can preview but not send.
  std::shared_ptr<http::Client> http;
  // Tests: a mock server instead of the Claude API.
  std::string claude_base_url;
  // The GitHub lookups' token (GITHUB_TOKEN); none: repos.txt only. And,
  // for tests, a mock server instead of GitHub.
  std::string github_token;
  std::string github_base_url;
};

// Runs one command line (without argv[0]). Returns the exit code: 0 on
// success, 1 if the command failed, 2 for a usage error.
int Run(std::span<const std::string_view> args, const Env &env);

// $XDG_CONFIG_HOME/micnote/host.key, else ~/.config/micnote/host.key
// (%APPDATA%\micnote\host.key on Windows); empty if none of those is set.
std::filesystem::path DefaultKeyPath(const std::function<const char *(const char *)> &getenv);

// The real world, for main(): ports are USB serial devices; the clock is
// the system's.
Opener UsbOpener();
std::uint64_t SystemNowMs();

// Writes rec as Ogg Opus to path, reporting on env as sync does ("name: ->
// path"). False if it isn't Opus or can't be written. Used by sync; exposed
// for tests.
bool WriteOpusFile(const recording::Recording &rec, const std::filesystem::path &path,
                   std::string_view name, const Env &env);

std::string Describe(const protocol::ClientError &error);
std::string Describe(recording::ReadError error);
std::string_view DeviceErrorName(micnote_v1_ErrorCode code);

}  // namespace micnote::cli
