// Feeds arbitrary text to the cloud path's redaction. Input: the text, then
// up to four NUL-separated words; the first byte's low bit says whether they
// are the user's terms or contacts' names.
//
// Oracles:
// - every "[" in the redacted text starts a placeholder the redactor made,
//   so nothing the user said can pass for one;
// - when nothing was dropped (no [SECRET] or [REDACTED]), Restore() gives
//   the text back (square brackets became parentheses; a term comes back
//   with the casing the user typed it in settings, so case is ignored).
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "planner/redact.hpp"

namespace {

std::string Lower(std::string s) {
  for (char &c : s) {
    if (c >= 'A' && c <= 'Z') {
      c = static_cast<char>(c - 'A' + 'a');
    }
  }
  return s;
}

bool PlaceholderAt(std::string_view s, std::size_t i) {
  const std::size_t close = s.find(']', i);
  if (close == std::string_view::npos) {
    return false;
  }
  const std::string_view p = s.substr(i, close - i + 1);
  if (p == "[SECRET]" || p == "[REDACTED]") {
    return true;
  }
  for (const std::string_view kind : {"[EMAIL_", "[PHONE_", "[TERM_", "[PERSON_"}) {
    if (p.starts_with(kind) && p.size() > kind.size() + 1) {
      const std::string_view n = p.substr(kind.size(), p.size() - kind.size() - 1);
      return n.find_first_not_of("0123456789") == std::string_view::npos;
    }
  }
  return false;
}

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
  if (size == 0) {
    return 0;
  }
  const bool names = (data[0] & 1) != 0;
  std::string_view rest(reinterpret_cast<const char *>(data) + 1, size - 1);
  const std::size_t nul = rest.find('\0');
  const std::string_view text = rest.substr(0, nul);
  std::vector<std::string> words;
  if (nul != std::string_view::npos) {
    rest.remove_prefix(nul + 1);
    while (words.size() < 4) {
      const std::size_t next = rest.find('\0');
      words.emplace_back(rest.substr(0, next));
      if (next == std::string_view::npos) {
        break;
      }
      rest.remove_prefix(next + 1);
    }
  }
  micnote::planner::RedactOptions options;
  (names ? options.names : options.terms) = std::move(words);
  micnote::planner::Redactor redactor(std::move(options));

  const std::string redacted = redactor.Redact(text);
  for (std::size_t i = redacted.find('['); i != std::string::npos; i = redacted.find('[', i + 1)) {
    if (!PlaceholderAt(redacted, i)) {
      __builtin_trap();
    }
  }
  if (redacted.find("[SECRET]") == std::string::npos &&
      redacted.find("[REDACTED]") == std::string::npos) {
    std::string expected(text);
    for (char &c : expected) {
      c = c == '[' ? '(' : c == ']' ? ')' : c;
    }
    if (Lower(redactor.Restore(redacted)) != Lower(expected)) {
      __builtin_trap();
    }
  }
  return 0;
}
