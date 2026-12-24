# Fresh-eyes audit of MoveBreak (#208)

The next version of MoveBreak would not have worked with Groundwork: it cancelled every request before the answer came back.
The copy installed today is version 1.1, which has no Groundwork code, so it is not affected.
Three smaller faults are also confirmed: one damaged history line blocks all later saves, a failed update retries every two seconds, and very long routines never sync.
Each has its own issue with a fix and tests; nothing you see in the app changes except that these things work.
Meeting and video detection, password storage and the update safety checks showed no significant problem.

Audited 2026-12-23 at `a1803a8`. "Reproduced" means a throwaway program compiled from the app's own
sources showed the fault, using temporary folders and a loopback server. "Reasoned" means it comes
from reading only. No live Groundwork service, real Keychain item or real app data was used.

## Correctness

| # | Finding | Evidence | Issue |
|---|---|---|---|
| C1 | Groundwork requests are cancelled by the app. The outbox and routine provider hold the client in a local variable, and the transport's `deinit` (added by #114) cancels its session. Completions become permanent failures; routine offers always fall back. | Reproduced in `-Onone` and `-O`: held client succeeded, production-style client returned `.cancelled`, although the server had answered 200. | [#209](https://github.com/mkny13/movebreak/issues/209) |
| C2 | One unreadable line in `sessions.jsonl` makes every later save fail after a relaunch. A partial write is left in place, and the next record is glued onto it. | Reproduced both. | [#210](https://github.com/mkny13/movebreak/issues/210) |
| C3 | A failed update install is retried on every poll and each attempt moves the daily update check another 24 hours away. | Loop and moving timer reproduced with a missing staged app. The routes to a missing staged app are reasoned. | [#211](https://github.com/mkny13/movebreak/issues/211) |
| C4 | A local routine of 41 or more exercises is estimated above the 30-minute limit of the sync format, so it never syncs. | Reproduced: 40 exercises valid, 41 and 65 rejected. | [#212](https://github.com/mkny13/movebreak/issues/212) |
| C5 | After a sync-queue read failure the menu keeps its old sync text. | Reasoned. | [#212](https://github.com/mkny13/movebreak/issues/212) |

C1 passed the existing tests because they either use a fake transport or deliberately hold the real
one. The missing check was the real transport used the way the app uses it.

## Design

These would change what the owner sees or reverse a recorded choice, so they are recommendations, not fixes.

1. **A new prompt can discard an open checklist** (reasoned). A prompt can appear while a checklist
   is open, and choosing from it calls `RoutineWindowController.show`, which closes the old checklist
   and drops its ticks (`RoutineWindow.swift:10-11`). Recommended: hold prompts while a checklist is open.
2. **Pausing does not end the current session** (reasoned). Pause during one meeting, resume during
   another, and the second may not prompt, because idle was never observed between them.
   Recommended: treat resume as a new session if the pause outlasted the session-end grace period.
3. **"Pending" includes failed items** (reasoned). One failed completion reads "1 Pending, 1 Needs
   Attention" (`GroundworkOutbox.swift`, `publishStatus`). Recommended: count each item once.
4. **The Retry menu item is never greyed out** (reasoned). The code sets `isEnabled`, but the menu
   uses AppKit's automatic enabling, which overrides it. Harmless: retrying an empty queue does nothing.
5. **Launch recovery refuses a damaged history** (reproduced; existing tests require it). After #210,
   saving works again, but a completion caught by a crash between the history write and the queue write
   is not recovered while the damage remains. Recommended: leave this until it happens in practice.

## What to delete

- **Unused code**, in [#212](https://github.com/mkny13/movebreak/issues/212):
  `SessionLogger.directoryPermissions`, `filePermissions`, `retryPendingSyncs()` and
  `logCompletion(routine:checkedIDs:)`.
- **Old audit evidence in `ARCHITECTURE.md`** (recommendation). About 39 KB of its 76 KB is dated audit
  and health-pass records rather than how the app works. Moving those sections to `docs/audits/` would
  halve what an agent must read. It is not done here because earlier issues chose that location.

## No significant problem found

- Detection order, debounce, cooldowns and poll scheduling.
- Token storage, origin binding, redirect policy and terminal secret entry.
- Update download, digest, extraction, signature and signer checks before staging.
- Outbox replacement, receipts, backoff and duplicate handling.
- Build, packaging, version-stamp and login-item gates. #200 covered these on the same day; its three
  gaps are closed.

## Not verified

- Anything against the real Groundwork service, including whether it accepts these requests.
- A real signed update installing and relaunching.
- The live menu, prompt and checklist windows. No app was launched or replaced.
