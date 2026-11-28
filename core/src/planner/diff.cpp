#include "planner/diff.hpp"

#include <charconv>
#include <cstdint>
#include <optional>
#include <string>

namespace micnote::planner {

namespace {

// The number at s[i..], moving i past it.
std::optional<std::int64_t> Number(std::string_view s, std::size_t &i) {
  std::int64_t n = 0;
  const auto [end, ec] = std::from_chars(s.data() + i, s.data() + s.size(), n);
  if (ec != std::errc() || n < 0) {
    return std::nullopt;
  }
  i = static_cast<std::size_t>(end - s.data());
  return n;
}

// "-12,5" or "+12" at s[i..]: the start line (a count, if any, is skipped:
// the hunk's own lines say how long it is).
std::optional<std::int64_t> Start(std::string_view s, std::size_t &i, char sign) {
  if (i >= s.size() || s[i] != sign) {
    return std::nullopt;
  }
  ++i;
  const auto start = Number(s, i);
  if (start && i < s.size() && s[i] == ',') {
    ++i;
    if (!Number(s, i)) {
      return std::nullopt;
    }
  }
  return start;
}

}  // namespace

void AddPatchLines(std::string_view path, std::string_view patch, DiffLines &out) {
  const std::string file(path);
  bool in_hunk = false;
  std::int64_t left = 0;  // the next line's number on each side
  std::int64_t right = 0;
  std::size_t at = 0;
  while (at < patch.size()) {
    std::size_t eol = patch.find('\n', at);
    eol = eol == std::string_view::npos ? patch.size() : eol;
    const std::string_view line = patch.substr(at, eol - at);
    at = eol + 1;
    if (line.starts_with("@@ ")) {
      std::size_t i = 3;
      const auto old_start = Start(line, i, '-');
      std::optional<std::int64_t> new_start;
      if (old_start && i < line.size() && line[i] == ' ') {
        ++i;
        new_start = Start(line, i, '+');
      }
      // Not a hunk header after all: skip to the next one.
      in_hunk = old_start.has_value() && new_start.has_value();
      left = old_start.value_or(0);
      right = new_start.value_or(0);
      continue;
    }
    if (!in_hunk || line.empty()) {
      continue;
    }
    switch (line.front()) {
      case ' ':
        out[{file, "LEFT"}].insert(left++);
        out[{file, "RIGHT"}].insert(right++);
        break;
      case '+':
        out[{file, "RIGHT"}].insert(right++);
        break;
      case '-':
        out[{file, "LEFT"}].insert(left++);
        break;
      default:  // "\ No newline at end of file"
        break;
    }
  }
}

std::optional<DiffLines> PrLines(const nlohmann::json &context) {
  if (!context.is_object() || !context.contains("pr") || !context.at("pr").is_object()) {
    return std::nullopt;
  }
  const nlohmann::json &pr = context.at("pr");
  const auto files = pr.find("files");
  return files != pr.end() ? LinesOf(*files) : DiffLines{};
}

DiffLines LinesOf(const nlohmann::json &files) {
  DiffLines out;
  if (!files.is_array()) {
    return out;
  }
  for (const nlohmann::json &f : files) {
    if (!f.is_object()) {
      continue;
    }
    const auto *path = f.contains("path") ? f.at("path").get_ptr<const std::string *>() : nullptr;
    const auto *patch =
        f.contains("patch") ? f.at("patch").get_ptr<const std::string *>() : nullptr;
    if (path != nullptr && patch != nullptr) {
      AddPatchLines(*path, *patch, out);
    }
  }
  return out;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup

}  // namespace micnote::planner
