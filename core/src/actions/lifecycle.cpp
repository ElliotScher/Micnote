#include "actions/lifecycle.hpp"

#include <array>
#include <utility>

namespace micnote::actions {

namespace {

constexpr std::array<std::pair<State, std::string_view>, 10> kStates{{
    {State::kDraft, "draft"},
    {State::kEditing, "editing"},
    {State::kConfirming, "confirming"},
    {State::kPending, "pending"},
    {State::kExecuting, "executing"},
    {State::kDone, "done"},
    {State::kUndone, "undone"},
    {State::kFailedRetryable, "failed_retryable"},
    {State::kFailed, "failed"},
    {State::kDiscarded, "discarded"},
}};

constexpr std::array<std::pair<Move, std::string_view>, 14> kMoves{{
    {Move::kEdit, "edit"},
    {Move::kConfirm, "confirm"},
    {Move::kCancel, "cancel"},
    {Move::kStart, "start"},
    {Move::kWait, "wait"},
    {Move::kSend, "send"},
    {Move::kRecall, "recall"},
    {Move::kSucceed, "succeed"},
    {Move::kFail, "fail"},
    {Move::kFailRetryable, "fail_retryable"},
    {Move::kRetry, "retry"},
    {Move::kReopen, "reopen"},
    {Move::kUndo, "undo"},
    {Move::kDiscard, "discard"},
}};

struct Edge {
  State from;
  Move move;
  State to;
};

constexpr Edge E(State from, Move move, State to) {
  return Edge{.from = from, .move = move, .to = to};
}

// Every allowed move; anything else is refused.
constexpr std::array<Edge, 22> kEdges{
    E(State::kDraft, Move::kEdit, State::kEditing),
    E(State::kEditing, Move::kEdit, State::kEditing),
    E(State::kDraft, Move::kConfirm, State::kConfirming),
    E(State::kEditing, Move::kConfirm, State::kConfirming),
    E(State::kConfirming, Move::kCancel, State::kEditing),
    E(State::kConfirming, Move::kStart, State::kExecuting),
    E(State::kConfirming, Move::kWait, State::kPending),
    E(State::kPending, Move::kSend, State::kExecuting),
    E(State::kPending, Move::kRecall, State::kConfirming),
    E(State::kExecuting, Move::kSucceed, State::kDone),
    E(State::kExecuting, Move::kFail, State::kFailed),
    E(State::kExecuting, Move::kFailRetryable, State::kFailedRetryable),
    E(State::kFailedRetryable, Move::kRetry, State::kExecuting),
    E(State::kFailed, Move::kReopen, State::kEditing),
    E(State::kFailed, Move::kEdit, State::kEditing),
    E(State::kDone, Move::kUndo, State::kUndone),
    E(State::kDraft, Move::kDiscard, State::kDiscarded),
    E(State::kEditing, Move::kDiscard, State::kDiscarded),
    E(State::kConfirming, Move::kDiscard, State::kDiscarded),
    E(State::kFailed, Move::kDiscard, State::kDiscarded),
    E(State::kFailedRetryable, Move::kDiscard, State::kDiscarded),
    E(State::kPending, Move::kDiscard, State::kDiscarded),
};

// The tables list every value in its enum's order, so a name is found by
// index (checked when this compiles).
template <typename T, std::size_t N>
consteval bool InOrder(const std::array<std::pair<T, std::string_view>, N> &names) {
  for (std::size_t i = 0; i < N; ++i) {
    if (static_cast<std::size_t>(names.at(i).first) != i) {
      return false;
    }
  }
  return true;
}
static_assert(InOrder(kStates) && static_cast<std::size_t>(State::kDiscarded) + 1 == 10);
static_assert(InOrder(kMoves) && static_cast<std::size_t>(Move::kDiscard) + 1 == 14);

template <typename T, std::size_t N>
std::string_view NameOf(const std::array<std::pair<T, std::string_view>, N> &names, T value) {
  return names.at(static_cast<std::size_t>(value)).second;
}

template <typename T, std::size_t N>
std::optional<T> Parse(const std::array<std::pair<T, std::string_view>, N> &names,
                       std::string_view text) {
  for (const auto &[v, name] : names) {
    if (name == text) {
      return v;
    }
  }
  return std::nullopt;
}

}  // namespace

std::string_view ToString(State s) { return NameOf(kStates, s); }
std::string_view ToString(Move m) { return NameOf(kMoves, m); }
std::optional<State> ParseState(std::string_view s) { return Parse(kStates, s); }
std::optional<Move> ParseMove(std::string_view m) { return Parse(kMoves, m); }

std::optional<State> Next(State from, Move move) {
  for (const Edge &e : kEdges) {
    if (e.from == from && e.move == move) {
      return e.to;
    }
  }
  return std::nullopt;
}

bool StartsExecution(Move m) { return m == Move::kStart || m == Move::kSend || m == Move::kRetry; }

bool EndsExecution(Move m) {
  return m == Move::kSucceed || m == Move::kFail || m == Move::kFailRetryable;
}

}  // namespace micnote::actions
