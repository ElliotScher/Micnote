// Feeds arbitrary decrypted chunk contents to the Ogg Opus writer: what a
// hostile or broken puck could put inside an authenticated recording. The
// first 9 bytes fill the header (frame length, rec_id); the rest is one
// chunk's plaintext.
//
// Oracles: no crash; if it writes, every page has the capture pattern and
// a correct CRC, and the audio pages carry exactly the input's packets.
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <span>
#include <vector>

#include "recording/ogg_writer.hpp"
#include "recording/reader.hpp"

namespace {

using micnote::recording::OggCrc;

// The packets of every page, joined across continuations.
bool Demux(std::span<const std::byte> ogg, std::vector<std::vector<std::byte>> &packets) {
  std::vector<std::byte> partial;
  std::size_t pos = 0;
  while (pos < ogg.size()) {
    if (ogg.size() - pos < 27 || std::memcmp(ogg.data() + pos, "OggS", 4) != 0) {
      return false;
    }
    const auto u8 = [&](std::size_t at) -> std::uint32_t {
      return std::to_integer<std::uint8_t>(ogg[pos + at]);
    };
    const std::size_t nsegs = u8(26);
    if (ogg.size() - pos < 27 + nsegs) {
      return false;
    }
    std::size_t body = 0;
    for (std::size_t k = 0; k < nsegs; ++k) {
      body += u8(27 + k);
    }
    const std::size_t len = 27 + nsegs + body;
    if (ogg.size() - pos < len) {
      return false;
    }
    std::vector<std::byte> page(ogg.begin() + static_cast<std::ptrdiff_t>(pos),
                                ogg.begin() + static_cast<std::ptrdiff_t>(pos + len));
    const std::uint32_t crc = u8(22) | (u8(23) << 8) | (u8(24) << 16) | (u8(25) << 24);
    std::memset(page.data() + 22, 0, 4);
    if (OggCrc(page) != crc) {
      return false;
    }
    std::size_t at = pos + 27 + nsegs;
    for (std::size_t k = 0; k < nsegs; ++k) {
      const std::size_t lace = u8(27 + k);
      partial.insert(partial.end(), ogg.begin() + static_cast<std::ptrdiff_t>(at),
                     ogg.begin() + static_cast<std::ptrdiff_t>(at + lace));
      at += lace;
      if (lace < 255) {
        packets.push_back(std::move(partial));
        partial.clear();
      }
    }
    pos += len;
  }
  return partial.empty();
}

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
  if (size < 9) {
    return 0;
  }
  micnote::recording::Recording rec;
  rec.header.codec = micnote::recording::kCodecOpus;
  rec.header.rate_hz = 16000;
  rec.header.frame_ms = data[0];
  std::memcpy(&rec.header.rec_id, data + 1, 8);
  rec.header.start_unix_ms = 1'790'000'000'000;
  const auto pt = std::as_bytes(std::span(data + 9, size - 9));
  if (!micnote::recording::ParsePlaintext(pt, rec)) {
    return 0;
  }
  const auto ogg = micnote::recording::WriteOggOpus(rec);
  if (!ogg) {
    return 0;
  }
  std::vector<std::vector<std::byte>> packets;
  if (!Demux(*ogg, packets)) {
    __builtin_trap();
  }
  // OpusHead and OpusTags, then the audio.
  if (packets.size() != rec.packets.size() + 2 ||
      !std::equal(rec.packets.begin(), rec.packets.end(), packets.begin() + 2)) {
    __builtin_trap();
  }
  return 0;
}
