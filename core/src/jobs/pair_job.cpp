#include "jobs/pair_job.hpp"

#include <algorithm>
#include <array>
#include <optional>
#include <string>
#include <utility>

#include "crypto/pairing.hpp"
#include "crypto/psa.hpp"
#include "protocol/client.hpp"
#include "protocol/session.hpp"
#include "recording/reader.hpp"
#include "store/repos.hpp"
#include <nlohmann/json.hpp>

namespace micnote::jobs {

namespace {

using nlohmann::json;
using Kind = JobError::Kind;

// GCOVR_EXCL_BR_START: what gcov reports uncovered here is gcc's exception
// cleanup for the strings and json; jobs_test.cpp has a case for each step.
JobResult Fail(std::string message) {
  return std::unexpected(JobError{.kind = Kind::kFatal, .message = std::move(message)});
}

std::string Why(const std::string &what, const protocol::ClientError &e) {
  std::string m = what + " failed";
  if (e.kind == protocol::ClientError::Kind::kDevice) {
    m += " (device error " + std::to_string(static_cast<int>(e.device)) + ")";
  }
  return m;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup

}  // namespace

JobResult RunPair(JobContext &ctx, const PairDeps &deps) {
  const json params = json::parse(ctx.job().params_json, nullptr, false);
  const auto usb = params.is_object() ? params.find("usb") : params.end();
  if (!params.is_object() || usb == params.end() || !usb->is_string()) {
    return Fail(R"(devices.pair needs {"usb": PORT})");
  }
  const auto name_it = params.find("name");
  const std::string name =
      name_it != params.end() && name_it->is_string() ? name_it->get<std::string>() : "Micnote";

  // The host's own key, made the first time: pairing is the whole setup.
  auto priv = secrets::GetOrCreate(*deps.secrets, secrets::kHostKey, crypto::kX25519KeySize);
  if (!priv) {
    return Fail("can't make or read this host's key");
  }
  std::array<std::byte, crypto::kX25519KeySize> bytes{};
  std::ranges::copy(*priv, bytes.begin());
  crypto::Wipe(*priv);
  auto host = recording::HostKey::FromPrivate(bytes);
  crypto::Wipe(bytes);
  // GCOVR_EXCL_START: any 32 bytes are an X25519 private key (it's clamped).
  if (!host) {
    return Fail("this host's stored key isn't a valid key");
  }
  // GCOVR_EXCL_STOP

  const std::string port = usb->get<std::string>();
  auto link = deps.open(port);
  if (!link) {
    return Fail("can't open " + port + ": is the puck plugged in?");
  }
  protocol::Client client(**link, deps.timeout);
  crypto::Nonce n_h{};
  // GCOVR_EXCL_START: PSA's RNG fails only without an OS entropy source.
  if (crypto::Init() != PSA_SUCCESS ||
      psa_generate_random(reinterpret_cast<std::uint8_t *>(n_h.data()), n_h.size()) !=
          PSA_SUCCESS) {
    return Fail("no random number source");
  }
  // GCOVR_EXCL_STOP
  const auto not_pairing = [](const protocol::ClientError &e, micnote_v1_ErrorCode code) {
    return e.kind == protocol::ClientError::Kind::kDevice && e.device == code;
  };
  constexpr std::string_view kNotInPairingMode =
      "the puck isn't in pairing mode: hold its button for 5 s, then try again";
  const auto hello = client.Hello(host->host_id(), n_h);
  if (!hello) {
    // Outside its pairing window, a puck refuses hosts it doesn't know.
    if (not_pairing(hello.error(), micnote_v1_ErrorCode_ERROR_CODE_UNPAIRED)) {
      return Fail(std::string(kNotInPairingMode));
    }
    return Fail(Why("Hello", hello.error()));
  }
  const auto device_id = protocol::DeviceId(*hello);
  const std::string device_hex = protocol::DeviceIdHex(device_id);

  const auto challenge = client.PairBegin(host->pub(), name);
  if (!challenge) {
    if (not_pairing(challenge.error(), micnote_v1_ErrorCode_ERROR_CODE_BAD_STATE)) {
      return Fail(std::string(kNotInPairingMode));
    }
    return Fail(Why("PairBegin", challenge.error()));
  }
  std::array<std::byte, crypto::kX25519KeySize> device_pub{};
  std::ranges::transform(challenge->device_pub, device_pub.begin(),
                         [](pb_byte_t b) { return std::byte{b}; });
  crypto::Nonce n_d{};
  std::ranges::transform(challenge->device_nonce, n_d.begin(),
                         [](pb_byte_t b) { return std::byte{b}; });
  auto pairing = crypto::DerivePairing(host->key(), host->pub(), device_pub,
                                       std::span<const std::byte, 8>(host->host_id()),
                                       std::span<const std::byte, 8>(device_id), n_h, n_d);
  if (!pairing) {
    // Best effort: the puck also drops it when its window closes.
    const bool told = static_cast<bool>(client.PairCancel());
    return Fail(told ? "the puck sent an invalid key; pairing cancelled"
                     : "the puck sent an invalid key; it will drop the pairing itself");
  }
  json colours = json::array();
  for (const std::uint8_t symbol : pairing->sas) {
    colours.push_back(std::string(crypto::SasColorName(symbol)));
  }
  ctx.Emit(json{{"type", "pairing.sas"},
                {"job", ctx.job().id},
                {"device_id", device_hex},
                {"colours", colours}}
               .dump());

  const auto slot = client.PairConfirm(deps.confirm_wait);
  if (!slot) {
    crypto::Wipe(pairing->link_key);
    return Fail(Why("Confirming on the puck", slot.error()) +
                ": press its button while the colours show");
  }
  // PairDone started the session: anything more on this link is sealed.
  client.StartSession(pairing->link_key, n_h, n_d);
  const bool kept =
      static_cast<bool>(deps.secrets->Set(secrets::LinkKeyName(device_hex), pairing->link_key));
  crypto::Wipe(pairing->link_key);
  if (!kept) {
    return Fail("paired, but the link key couldn't be stored: pair again");
  }
  store::DbResult<std::int64_t> stored = 0;
  ctx.WithDb([&](store::Db &db) {
    store::Device d;
    if (auto known = store::FindDevice(db, device_id); known && *known) {
      d = **known;
    }
    d.device_id = device_id;
    if (d.name.empty()) {  // a puck has no name of its own: one to tell it apart
      d.name = "Puck " + device_hex.substr(device_hex.size() - 4);
    }
    if (hello->device_info.has_fw_version) {
      const auto &v = hello->device_info.fw_version;
      d.fw_version =
          std::to_string(v.major) + "." + std::to_string(v.minor) + "." + std::to_string(v.patch);
    }
    d.host_slot = static_cast<std::int64_t>(*slot);
    d.paired_at = ctx.Now();
    stored = store::UpsertDevice(db, d);
  });
  if (!stored) {
    return Fail("paired, but the puck couldn't be saved: " + stored.error().message);
  }
  ctx.Emit(json{
      {"type", "device.paired"}, {"job", ctx.job().id}, {"device_id", device_hex}, {"slot", *slot}}
               .dump());
  return {};
}
// GCOVR_EXCL_BR_STOP

}  // namespace micnote::jobs
