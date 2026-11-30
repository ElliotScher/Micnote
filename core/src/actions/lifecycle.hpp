// An action's life (stage 4 §4.2), shared by every connector. The core owns
// it (decided 2026-11-29): the app asks for one move at a time, and the core
// allows only these, so nothing is ever sent that wasn't confirmed, and
// nothing is sent without a record.
//
//   edit            draft, editing, failed -> editing
//   confirm         draft, editing         -> confirming
//   cancel          confirming             -> editing
//   start           confirming             -> executing
//   wait            confirming             -> pending (a send window)
//   send            pending                -> executing
//   recall          pending                -> confirming
//   succeed         executing              -> done
//   fail            executing              -> failed
//   fail_retryable  executing              -> failed_retryable
//   retry           failed_retryable       -> executing
//   reopen          failed                 -> editing
//   undo            done                   -> undone
//   discard         draft, editing, confirming, pending, failed,
//                   failed_retryable       -> discarded
//
// - edit saves a new revision (the user's); the state becomes editing, which
//   also keeps a new plan of the recording from replacing it.
// - confirm fixes the revision that may run; nothing can be edited after it.
// - wait is the send window (email's 10 s): pending until send, or recall
//   (the user's Undo), which goes back to confirming. An app that quits in
//   the window finds it back in confirming: never sent silently.
// - an app that quits while executing finds it failed_retryable: the outcome
//   isn't known, and a retry checks the service by the idempotency key.
// - undo is the connector's own (closing an issue); recorded once it worked.
#pragma once

#include <cstdint>
#include <optional>
#include <string_view>

namespace micnote::actions {

enum class State : std::uint8_t {
  kDraft,
  kEditing,
  kConfirming,
  kPending,
  kExecuting,
  kDone,
  kUndone,
  kFailedRetryable,
  kFailed,
  kDiscarded,
};

enum class Move : std::uint8_t {
  kEdit,
  kConfirm,
  kCancel,
  kStart,
  kWait,
  kSend,
  kRecall,
  kSucceed,
  kFail,
  kFailRetryable,
  kRetry,
  kReopen,
  kUndo,
  kDiscard,
};

std::string_view ToString(State s);
std::string_view ToString(Move m);
std::optional<State> ParseState(std::string_view s);
std::optional<Move> ParseMove(std::string_view m);

// Where `move` takes an action in `from`; nullopt if it isn't allowed there.
std::optional<State> Next(State from, Move move);

// Moves that begin a run of the connector (an executions row).
bool StartsExecution(Move m);
// Moves that end one (its outcome).
bool EndsExecution(Move m);

}  // namespace micnote::actions
