// The pairing job ("devices.pair@1" {usb, name?}; stage 4 PR 2): pairs this
// host with a puck in its pairing window, over USB, as `micnote-cli pair`
// does (protocol section 8).
// 1. The host key is made the first time (secret "host.key"), so pairing is
//    the app's whole setup: no separate keygen.
// 2. Hello, then PairBegin with the host's public key and name.
// 3. Both sides work out the link key and the same four colours; the job
//    emits {"type":"pairing.sas","job","device_id","colours":[...]} so the
//    app can show them. Over USB the cable is what's trusted (the colours
//    are shown, not compared); over BLE (stage 5) the user compares them.
// 4. The user presses the puck's button (PairConfirm, up to a minute).
// 5. The link key is stored (secret "pucks/<device id>.link"; the app saves
//    it on secrets.changed), and the puck in the store, with its slot:
//    {"type":"device.paired","job","device_id","slot"}.
// Every failure is final: pairing is something the user retries by hand.
#pragma once

#include <chrono>

#include "jobs/queue.hpp"
#include "jobs/sync_job.hpp"

namespace micnote::jobs {

struct PairDeps {
  secrets::Secrets *secrets = nullptr;
  Opener open;
  std::chrono::milliseconds timeout = std::chrono::seconds(5);
  // How long the user has to press the puck's button.
  std::chrono::milliseconds confirm_wait = std::chrono::seconds(60);
};

JobResult RunPair(JobContext &ctx, const PairDeps &deps);

}  // namespace micnote::jobs
