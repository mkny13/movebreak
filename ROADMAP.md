# MoveBreak roadmap

This document is the canonical boundary between shipped MoveBreak behavior and planned
work. [ARCHITECTURE.md](ARCHITECTURE.md) specifies the implementation that exists today;
[README.md](README.md) explains how to use it.

## Shipped today

MoveBreak currently:

- detects meetings and watched video from CoreAudio stream state plus selective browser-tab
  inspection;
- manages a debounced, one-prompt-per-session lifecycle on a serialized background path;
- offers Groundwork-generated routines, with explicitly labeled cached or saved-local fallback,
  in native floating panels;
- lets the user edit those routines locally and records explicitly checked exercises;
- durably appends structured completion history locally, then syncs through an origin-bound,
  idempotent Groundwork outbox with visible retry state;
- provides configurable Groundwork transport with strict versioned models, separate origin-bound
  credentials, an atomically persisted labeled offline routine cache, and clinical HUD context; and
- checks GitHub releases through a fail-closed digest, bundle, containment, and signer trust
  boundary.

Groundwork feeds the MoveBreak offer/checklist UI and receives new completions. Active Notion
code is retired; legacy history, pending files, preferences, and credentials remain untouched.

## Planned Groundwork migration

[Issue #2](https://github.com/mkny13/movebreak/issues/2) is the open umbrella. The first two
backend stages belong to `mkny13/groundwork` even though their coordinating issues are tracked
in this repository; the remaining stages change `mkny13/movebreak`. Issue #5's client-side
infrastructure, HUD wiring, and MoveBreak completion delivery are shipped.

| Issue | Implementation repository | Depends on | Planned boundary |
|---|---|---|---|
| [#3 — Groundwork routine contract](https://github.com/mkny13/movebreak/issues/3) | `mkny13/groundwork` | — | Authenticated, versioned, read-only routine endpoint and shared wire contract. |
| [#4 — Groundwork completion persistence](https://github.com/mkny13/movebreak/issues/4) | `mkny13/groundwork` | #3 | Atomic, idempotent completion persistence into existing History and load accounting. |
| [#5 — MoveBreak transport and offline cache](https://github.com/mkny13/movebreak/issues/5) | `mkny13/movebreak` | #3 | Native client, separate credentials, strict response models, and labeled cache or bundled fallback; no HUD wiring yet. |
| [#6 — Generated-routine HUD](https://github.com/mkny13/movebreak/issues/6) | `mkny13/movebreak` | #5 | **Shipped:** generated prompt/checklist path preserving IDs, authored order, warnings, provenance, and honest actual-dose capture; no new sync path yet. |
| [#7 — Durable completion sync and Notion retirement](https://github.com/mkny13/movebreak/issues/7) | `mkny13/movebreak` | #4 and #6 | **Shipped:** durable origin-bound Groundwork outbox and receipts; active Notion paths removed without deleting historical local data or credentials. |

The dependency shape is #3 → (#4 and #5), #5 → #6, and (#4 and #6) → #7. Thus #4 and
#5 may proceed independently after #3; #7 is the final client cutover.

The native detection pipeline, session lifecycle, main-thread UI boundary, floating-panel
behavior, and local history remain MoveBreak responsibilities throughout this sequence.

## Components after the client cutover

The local fallback and history components remain intentional shipped behavior:

| Current component | Current role | Migration boundary |
|---|---|---|
| Static exercise catalog | Source of all current exercise content and default routine seeds. | #5 establishes bundled content as a labeled no-cache fallback; #6 displays that fallback alongside the generated path. |
| Local routine store and editor | Source of prompt/menu choices and user customization. | #6 keeps editable saved routines as explicit local fallbacks; no current issue authorizes deleting the editor or saved data. |
| Local routine models and shuffle | Resolve and order all current checklist content. | #6 extends the display/completion models and adds a generated path that preserves server order while retaining existing shuffle behavior for local routines. |
| Local JSONL history | First persistence step for every current completion. | #7 extended records backward-compatibly; only new structured records reconcile, so old history is never uploaded automatically. |
| Legacy Notion Keychain item, preference, and pending queue | Inert historical user data. | #7 removed all active setup/request paths and deliberately leaves these artifacts untouched for user-controlled cleanup. |

Cached or local fallback content remains labeled honestly and is never presented as fresh
Groundwork clinical validation.

## Correctness scan dispositions (#158)

Each correctness scan completed as part of [#158](https://github.com/mkny13/movebreak/issues/158)
either found no defects or filed separate `type:bug` issues for each one:

| Scan issue | Status | Bug issues |
|---|---|---|
| [#159](https://github.com/mkny13/movebreak/issues/159) | Completed ([#169](https://github.com/mkny13/movebreak/pull/169)) | None found |
| [#160](https://github.com/mkny13/movebreak/issues/160) | Completed ([#181](https://github.com/mkny13/movebreak/pull/181); original PR #168 closed unmerged) | [#173](https://github.com/mkny13/movebreak/issues/173) (fixed by [#178](https://github.com/mkny13/movebreak/pull/178)), [#174](https://github.com/mkny13/movebreak/issues/174) (fixed by [#177](https://github.com/mkny13/movebreak/pull/177)), [#175](https://github.com/mkny13/movebreak/issues/175) (fixed by [#176](https://github.com/mkny13/movebreak/pull/176)) |
| [#161](https://github.com/mkny13/movebreak/issues/161) | Completed ([#170](https://github.com/mkny13/movebreak/pull/170)) | [#182](https://github.com/mkny13/movebreak/issues/182) (fixed by [#188](https://github.com/mkny13/movebreak/pull/188)), [#183](https://github.com/mkny13/movebreak/issues/183) (fixed by [#187](https://github.com/mkny13/movebreak/pull/187)), [#184](https://github.com/mkny13/movebreak/issues/184) (fixed by [#186](https://github.com/mkny13/movebreak/pull/186)) |
| [#162](https://github.com/mkny13/movebreak/issues/162) | Completed ([#167](https://github.com/mkny13/movebreak/pull/167)) | [#166](https://github.com/mkny13/movebreak/issues/166) (fixed by [#172](https://github.com/mkny13/movebreak/pull/172)) |
| [#163](https://github.com/mkny13/movebreak/issues/163) | Completed ([#164](https://github.com/mkny13/movebreak/pull/164)) | [#165](https://github.com/mkny13/movebreak/issues/165) (fixed by [#171](https://github.com/mkny13/movebreak/pull/171)) |

Verification (#190, following #189): all eight `type:bug` issues (#165, #166, #173, #174,
#175, #182, #183, #184) are `CLOSED`, labelled `type:bug`, and were audited as distinct,
non-duplicate defects. Each cites `file:line` evidence and a deterministic repro (#175 now
cites `Routines.swift:59-67`, pre-fix `RoutineWindow.swift:66-78`, and the repro pinned at
`GroundworkSelfTests.swift:1361`). #159 recorded "None found".
Re-verification #193 confirmed these dispositions and #160's merged scan evidence in PR #181 (merge commit `686fa1c` on `main`).

### Routine/completion coverage index (#160)

[PR #181](https://github.com/mkny13/movebreak/pull/181) merged as
`686fa1c7a2ee4edcf70263894313887025c27106`, with a successful
[verify check](https://github.com/mkny13/movebreak/actions/runs/48432118037/job/148761197771).
The five groups below map to assertions in the integrated suites (source lines at `d3a4401`):

| Boundary group | Owning suite and source locations | Named assertions |
|---|---|---|
| Saved-routine state | [DetectionSelfTests.swift](Sources/MoveBreak/DetectionSelfTests.swift), `runRoutineBoundaryCases`, lines 392–405 | “absent routines use seeds”; “undecodable routines use seeds without overwriting stored data”; “saved empty list stays empty after reload”; “empty routine persists but is not offered” |
| Catalog-ID resolution | [DetectionSelfTests.swift](Sources/MoveBreak/DetectionSelfTests.swift), `runRoutineBoundaryCases`, lines 411–431 | “resolution skips missing IDs and retains pick and first-seen area order” (also checks all-missing IDs); “repeated picker inclusion does not duplicate IDs”; “picker removal restores empty routine” |
| Local ordering | [DetectionSelfTests.swift](Sources/MoveBreak/DetectionSelfTests.swift), `runRoutineBoundaryCases`, lines 438–456 | “catalog grouping preserves area and within-area first appearance”; “local shuffle partitions \(exercises.count) picks without loss” (empty, singleton and mixed duplicate picks) |
| Generated ordering | [GroundworkSelfTests.swift](Sources/MoveBreak/GroundworkSelfTests.swift), `runHUDDomainCases`, lines 689–692 | “generated shuffle preserves authored pause-before-walk order” |
| Completion/warning invariants | [GroundworkSelfTests.swift](Sources/MoveBreak/GroundworkSelfTests.swift), `runHUDDomainCases`, lines 663–736; [DetectionSelfTests.swift](Sources/MoveBreak/DetectionSelfTests.swift), `runRoutineBoundaryCases`, lines 423–425 | “item warning applies only when its item is checked”; “partial completion excludes unchecked item and its supplied dose”; “warnings are absent for unchecked work and deduplicated in encounter order”; “blank or missing warning reasons reject completion without consuming the session”; “completion retains checked authored order, doses and trimmed required overrides only”; “unchecked items contribute no doses or warning overrides”; “duplicate snapshot IDs are rejected by completion validation” |

Runner wiring: `DetectionSelfTests.run` calls `runRoutineBoundaryCases` (line 914),
and `GroundworkSelfTests.run` calls `runHUDDomainCases` (line 1504).
[SelfTest.swift](Sources/MoveBreak/SelfTest.swift) registers both suites (lines 9 and 13)
and executes every registered suite (lines 32–36) through `--self-test` in the full build.

## Completion criteria for the migration

The umbrella is complete only after all five child implementations merge with their
dependency gates satisfied, native and backend tests pass, generated routines retain warnings
and provenance, confirmed completions are locally durable before network I/O, retries are
idempotent, and Groundwork History/analytics reflect the work. Notion retirement occurs last,
without deleting or silently importing legacy data.
