// An action's life (actions/lifecycle.hpp): every state and move, checked
// against the table written out here, so a change to the rules has to change
// both.
#include <gtest/gtest.h>

#include <array>
#include <map>
#include <string>
#include <utility>

#include "actions/lifecycle.hpp"

namespace {

using micnote::actions::Move;
using micnote::actions::State;
namespace a = micnote::actions;

constexpr std::array kAllStates{
    State::kDraft, State::kEditing, State::kConfirming,      State::kPending, State::kExecuting,
    State::kDone,  State::kUndone,  State::kFailedRetryable, State::kFailed,  State::kDiscarded};
constexpr std::array kAllMoves{Move::kEdit, Move::kConfirm,       Move::kCancel, Move::kStart,
                               Move::kWait, Move::kSend,          Move::kRecall, Move::kSucceed,
                               Move::kFail, Move::kFailRetryable, Move::kRetry,  Move::kReopen,
                               Move::kUndo, Move::kDiscard};

TEST(Lifecycle, NamesRoundTrip) {
  for (const State s : kAllStates) {
    EXPECT_EQ(a::ParseState(a::ToString(s)), s) << a::ToString(s);
  }
  for (const Move m : kAllMoves) {
    EXPECT_EQ(a::ParseMove(a::ToString(m)), m) << a::ToString(m);
  }
  EXPECT_EQ(a::ToString(State::kFailedRetryable), "failed_retryable");
  EXPECT_EQ(a::ToString(Move::kFailRetryable), "fail_retryable");
  EXPECT_FALSE(a::ParseState("confirmed"));  // stage 3's placeholder
  EXPECT_FALSE(a::ParseMove("send_now"));
}

TEST(Lifecycle, OnlyTheseMovesAreAllowed) {
  const std::map<std::pair<State, Move>, State> allowed = {
      {{State::kDraft, Move::kEdit}, State::kEditing},
      {{State::kEditing, Move::kEdit}, State::kEditing},
      {{State::kFailed, Move::kEdit}, State::kEditing},
      {{State::kDraft, Move::kConfirm}, State::kConfirming},
      {{State::kEditing, Move::kConfirm}, State::kConfirming},
      {{State::kConfirming, Move::kCancel}, State::kEditing},
      {{State::kConfirming, Move::kStart}, State::kExecuting},
      {{State::kConfirming, Move::kWait}, State::kPending},
      {{State::kPending, Move::kSend}, State::kExecuting},
      {{State::kPending, Move::kRecall}, State::kConfirming},
      {{State::kExecuting, Move::kSucceed}, State::kDone},
      {{State::kExecuting, Move::kFail}, State::kFailed},
      {{State::kExecuting, Move::kFailRetryable}, State::kFailedRetryable},
      {{State::kFailedRetryable, Move::kRetry}, State::kExecuting},
      {{State::kFailed, Move::kReopen}, State::kEditing},
      {{State::kDone, Move::kUndo}, State::kUndone},
      {{State::kDraft, Move::kDiscard}, State::kDiscarded},
      {{State::kEditing, Move::kDiscard}, State::kDiscarded},
      {{State::kConfirming, Move::kDiscard}, State::kDiscarded},
      {{State::kPending, Move::kDiscard}, State::kDiscarded},
      {{State::kFailed, Move::kDiscard}, State::kDiscarded},
      {{State::kFailedRetryable, Move::kDiscard}, State::kDiscarded},
  };
  for (const State s : kAllStates) {
    for (const Move m : kAllMoves) {
      const auto want = allowed.find({s, m});
      EXPECT_EQ(a::Next(s, m), want == allowed.end() ? std::nullopt : std::optional(want->second))
          << a::ToString(m) << " from " << a::ToString(s);
    }
  }
}

TEST(Lifecycle, TheGuarantees) {
  // Nothing runs, or is edited, without passing through confirming.
  for (const State s : kAllStates) {
    if (s != State::kConfirming && s != State::kPending && s != State::kFailedRetryable) {
      EXPECT_FALSE(a::Next(s, Move::kStart)) << a::ToString(s);
      EXPECT_FALSE(a::Next(s, Move::kSend)) << a::ToString(s);
    }
    if (const auto to = a::Next(s, Move::kEdit)) {
      EXPECT_NE(s, State::kConfirming);
      EXPECT_NE(s, State::kFailedRetryable) << "its outcome isn't known: no editing";
    }
  }
  // Done, undone and discarded are final, but for undoing a done one.
  for (const Move m : kAllMoves) {
    EXPECT_FALSE(a::Next(State::kUndone, m));
    EXPECT_FALSE(a::Next(State::kDiscarded, m));
    EXPECT_EQ(a::Next(State::kDone, m).has_value(), m == Move::kUndo);
  }
}

TEST(Lifecycle, RunsStartAndEnd) {
  for (const Move m : kAllMoves) {
    EXPECT_EQ(a::StartsExecution(m), m == Move::kStart || m == Move::kSend || m == Move::kRetry);
    EXPECT_EQ(a::EndsExecution(m),
              m == Move::kSucceed || m == Move::kFail || m == Move::kFailRetryable);
  }
}

}  // namespace
