// Pairing and session crypto, the host's side (docs/protocol.md sections 3
// and 8). The puck's is firmware/app/src/crypto/pairing.c; both are checked
// against the same known answers.
//
//   ss       = X25519(host_priv, device_pub)
//   link_key = HKDF-SHA256(ss, salt = host_id | device_id,
//                          info = "micnote/v1/link", L = 32)
//   sas      = HKDF-SHA256(ss, salt = n_h | n_d,
//                          info = "micnote/v1/sas" | host_pub | device_pub, L = 4)
//   symbol i = sas[i] mod 6
//   proof    = HMAC-SHA256(link_key, "puck" or "host" | n_h | n_d)
//
// Once the session starts (Ok to Auth, or PairDone), every frame carries a
// tag (protocol section 3, "Sealed frames"):
//   k_to_puck = HMAC-SHA256(link_key, "hkey" | n_h | n_d)
//   k_to_host = HMAC-SHA256(link_key, "pkey" | n_h | n_d)
//   tag       = HMAC-SHA256(k, counter as 8 bytes little-endian | frame)[:16]
// with a counter per direction, from 0, never sent.
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <string_view>

#include "crypto/psa.hpp"

namespace micnote::crypto {

inline constexpr std::size_t kNonceSize = 16;
inline constexpr std::size_t kLinkKeySize = 32;
inline constexpr std::size_t kProofSize = 32;
inline constexpr std::size_t kSasSymbols = 4;
inline constexpr std::uint8_t kSasColors = 6;
inline constexpr std::string_view kProofPuck = "puck";
inline constexpr std::string_view kProofHost = "host";
inline constexpr std::string_view kSessionToPuck = "hkey";
inline constexpr std::string_view kSessionToHost = "pkey";
inline constexpr std::size_t kFrameTagSize = 16;

using Nonce = std::array<std::byte, kNonceSize>;
using LinkKey = std::array<std::byte, kLinkKeySize>;
using Proof = std::array<std::byte, kProofSize>;
using Sas = std::array<std::uint8_t, kSasSymbols>;
using FrameTag = std::array<std::byte, kFrameTagSize>;

// One session's frame keys, one per direction.
struct SessionKeys {
  LinkKey to_puck{};
  LinkKey to_host{};
};

struct Pairing {
  LinkKey link_key{};
  Sas sas{};
};

enum class PairError : std::uint8_t {
  // device_pub is a low-order point: the shared secret would be public.
  kLowOrder,
  // A PSA call failed.
  kCrypto,
};

std::expected<Pairing, PairError> DerivePairing(
    const Key &host_priv, std::span<const std::byte, kX25519KeySize> host_pub,
    std::span<const std::byte, kX25519KeySize> device_pub, std::span<const std::byte, 8> host_id,
    std::span<const std::byte, 8> device_id, const Nonce &n_h, const Nonce &n_d);

// label is kProofPuck or kProofHost.
Proof MakeProof(const LinkKey &link_key, std::string_view label, const Nonce &n_h,
                const Nonce &n_d);

// In constant time.
bool VerifyProof(const LinkKey &link_key, std::string_view label, const Nonce &n_h,
                 const Nonce &n_d, std::span<const std::byte> proof);

// n_d is the puck's nonce on this link: HelloAck's, or after pairing the
// PairChallenge's (the one the link key and proofs used).
SessionKeys DeriveSessionKeys(const LinkKey &link_key, const Nonce &n_h, const Nonce &n_d);

// The tag of one frame (its length prefix and body, as sent).
FrameTag MakeFrameTag(const LinkKey &key, std::uint64_t counter, std::span<const std::byte> frame);

// In constant time.
bool VerifyFrameTag(const LinkKey &key, std::uint64_t counter, std::span<const std::byte> frame,
                    std::span<const std::byte, kFrameTagSize> tag);

// "red", "green", "blue", "yellow", "cyan", "magenta" for symbols 0-5.
std::string_view SasColorName(std::uint8_t symbol);

}  // namespace micnote::crypto
