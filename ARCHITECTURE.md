# MoveBreak architecture

This document is the canonical description of MoveBreak's shipped implementation. It
describes the current code, including the Groundwork-generated HUD and durable completion
path. See [ROADMAP.md](ROADMAP.md)
for future work and [README.md](README.md) for user setup, operation, and troubleshooting.

## Runtime boundary and entry points

MoveBreak is a single, menu-bar-only macOS process. It uses AppKit for application and
window lifecycle, SwiftUI for panel content, CoreAudio for process stream state, and
Foundation/Security for persistence, networking, subprocesses, and Keychain access. It has
no service process, database, Xcode project, Swift package, or third-party dependency.

The executable first rejects command-line secrets. Help, version, self-test, browser-tab
probe, live diagnostics, interactive Groundwork setup, one-shot update check, and same-user
remote-control flags terminate without entering the long-running app. Demo and status-check
flags instead modify an app launch. Normal launch creates `AppDelegate`, selects accessory
activation policy (no Dock icon), and enters the AppKit run loop.

`AppDelegate` is the composition root. It owns the detector, routine store and provider, three panel
controllers, status item, timer, and polling scheduler; wires prompt completion into the
shared session logger; registers the remote-control listener; and supplies the updater's
idle predicate. At launch it reconciles structured local history into the Groundwork outbox
and begins eligible delivery before checking CoreAudio support. Unsupported systems keep the status item and remote-control listener but
do not start polling or updates. The three demo modes also return before polling and updates.

## Observation-to-completion data flow

1. A main-run-loop timer requests a poll at the configured interval. `SerialPollScheduler`
   admits only one poll at a time and drops ticks while one is in flight.
2. On its private utility queue, the detector reads CoreAudio's per-process input/output
   stream flags first. It resolves PID and bundle identity only for objects with a live
   stream. Missing bundle IDs use a fallback identity cache keyed by CoreAudio object and
   PID; entries expire after 10 seconds and are removed when the object disappears, bounding
   reuse while preventing a recycled PID from silently inheriting stale identity.
3. Classification applies the three stages below. Browser AppleScript runs only when a
   supported browser owns a live output stream; recent tab results have a short cache.
4. The same serial scheduler accepts the observation into the debounced session lifecycle.
   A generation token discards work begun before pause, resume, or shutdown.
5. When one prompt is due for the open session, the callback crosses to the main queue and
   presents loading state while the provider requests one configured-duration Groundwork
   routine. Manual menu and remote `--show` requests use the same path; no request occurs in
   audio polling or at startup. `RoutineOfferGate` holds any of these prompts while a checklist
   is open and makes no request until then; closing the checklist by any route releases one
   prompt for the current state, however many were held. Pause or a local start discards it.
   Cancellation plus presentation generations discard results
   after close, timeout, replacement, or routine start.
6. A live or cached generated response becomes one numbered offer. Empty, auth, malformed,
   unavailable, unconfigured, and local-fallback states are labeled distinctly; saved local
   routines remain selectable fallback content. Generated items preserve server order, while
   local starts still partition-shuffle walk-safe work before pause-belt work.
7. The checklist displays authored dose/cues, inclusion reasons, treadmill safety, and warning
   message/rationale/source. A checked generated item explicitly confirms its displayed dose;
   editable deviation fields retain only entered observations, and warnings affecting checked
   work require a reason. Pressing Done emits one structured per-run completion with stable UUID,
   timestamps, snapshot, canonical checked IDs, actual dose, and warning overrides. The session
   logger durably appends the complete snapshot and destination origin to local JSONL, then
   atomically adds it to a separate versioned Groundwork outbox. Done closes the HUD only after
   both writes succeed; a disk error stays visible and retryable in the checklist. Delivery is
   asynchronous and never runs from the detector polling path.

## Detection and classification

CoreAudio's macOS 14.4 process-object API is the observation boundary. MoveBreak reads
whether a process has a running input or output stream; it does not capture audio. All
stages first exclude configured ignored applications, including their helpers:

1. A configured meeting application with live input is `meeting`.
2. A configured native player with live output is `video`.
3. A configured browser with live output is inspected through AppleScript. An active call
   tab outranks other content. Otherwise the active tab is trusted first, with music checked
   before video because music URL patterns can be more specific. If it is inconclusive, the
   active tab from each browser window is accepted only for an unambiguous call or one video
   with no music conflict.

Unknown or ambiguous browser audio is deliberately classified as idle. URL matching enforces
host boundaries and compares normalized host-plus-path values. Browser targets are limited to
five built-in AppleScript dialects even if preferences contain other bundle IDs. Diagnostics
sanitize URLs to host-level output unless verbose mode is explicitly selected; verbose output
is therefore an explicit browsing-data disclosure.

`SessionLifecycle` debounces state changes, preserves one logical session across short idle
gaps and meeting-to-video transitions, prompts at most once per session, and applies separate
decline and timeout cooldowns. After continuous idle exceeds the configured grace period,
the next active observation opens a new session. Resuming after a pause of ten minutes or more does
the same, because nothing was observed meanwhile; cooldowns still apply.

## Concurrency and UI boundary

AppKit creation and mutation belong on the main thread. `FloatingPanel` asserts that its
initializer runs there, and detector callbacks use `onMain` before touching panel or status
UI. The polling scheduler owns slow CoreAudio/AppleScript inspection and serializes all
detector lifecycle mutations on one utility queue; accepted results return to the main queue.
Provider URLSession callbacks and cache resolution return through `onMain`; prompt presentation
IDs and provider generations suppress stale UI mutations. Prompt decline, timeout, and
routine-start mutations are sent to the detection queue. The session logger serializes history
writes, while the outbox serializes atomic state changes and one in-flight Groundwork request;
URLSession completions dispatch back to the outbox queue. Updater network callbacks return to the main queue,
while archive download and verification run on a utility queue. Download completion has one
locked terminal outcome; a timeout cancels and drains the URLSession callback before staging
cleanup, so late or repeated callbacks cannot write the archive. Installation is gated on the
app being unpaused and idle with no MoveBreak panel visible.

The shared panel is non-activating, floating, and full-screen auxiliary. Prompt and checklist
windows therefore appear without proactively stealing focus and can join full-screen spaces.
The deliberately opened routine editor uses centered placement.

## Routine and catalog ownership

The bundled exercise catalog is the current source of exercise names, areas, dose text,
cues, posture, and treadmill-safety tags. The local routine store owns user-created routine
names and ordered catalog IDs, JSON-encoded in `UserDefaults`. On first launch it seeds three
editable routines. An intentionally saved empty routine list remains empty; absent or
undecodable saved data restores the three seeds. Empty individual routines remain editable
but are omitted from the prompt and menu, and missing catalog IDs are skipped during
resolution.

Resolved local routines copy catalog exercises into the display model. Each local launch shuffles
walk-safe and pause-belt partitions independently while keeping the safe partition first.
The local checklist groups exercises by the order in which each area first appears and preserves
relative order within an area; this grouping can move later exercises next to earlier ones in
the same area. Generated routines bypass both shuffle and area grouping so canonical item order
survives display and completion. Unknown treadmill safety is treated conservatively as pause-belt.
The static catalog, local routine editor, and saved routines are live product behavior, not
dead abstractions; their role during Groundwork migration is defined in the roadmap.

## Configuration, credentials, and persistence

`Preferences` reads and normalizes detection lists, URL patterns, timing values, and non-secret
Groundwork settings from the app's `com.mike.movebreak` `UserDefaults` domain. Invalid or
empty normalized overrides fall back to built-in values; numeric settings are bounded, and
the browser list cannot expand beyond implementations with a known AppleScript dialect.
`RoutineStore` uses the same defaults domain under its JSON-encoded `savedRoutines` key.

Groundwork setup is available through `--configure-groundwork`, and prompt/manual invocations
use it to request generated routines. Setup accepts HTTPS deployment roots (or explicit loopback HTTP for
development), an existing location ID, and a 1–30 minute default. It commits non-secret values
to preferences only after writing the token to the separate
`com.mike.MoveBreak.groundwork` Keychain service, under an account derived from the exact
scheme/host/port origin. A newly selected origin therefore cannot retrieve another origin's
token. Tokens enter through echo-disabled terminal input, remain in device-only Keychain storage
and private client memory, and are attached only as an Authorization header. Setup never
reflects backend error text. No environment, process argument, or UserDefaults token path exists.
Base URLs reject user information, encoded or non-root paths, queries, fragments, encoded
hosts, and invalid ports. HTTP is limited to exact localhost, 127.0.0.1, or IPv6 loopback;
the client uses the validated canonical root.

The Groundwork client has injectable asynchronous transport, a bounded request timeout,
cancellation, typed authentication/retryable/permanent failures, strict version-1 model
validation, and GET/POST request construction. The transport creates its session on first send,
serializing initialization with a lock. The session retains a separate stateless delegate that
has no reference to the transport; transport teardown invalidates and cancels an initialized
session without creating an unused one. Each `GroundworkClient` request keeps its transport alive
until its response arrives, so the outbox and routine provider may drop the client immediately;
the transport is then released. Cancellation handles retain their task, not the
transport. Offline URLProtocol lifetime tests cover completed, failed, cancelled, pending,
and never-started transports with weak references and bounded callback waits. A configuration
factory allows those tests to intercept requests without network access.
Its URLSession redirect delegate allows only
same-origin redirects and rejects cross-origin or HTTPS-to-HTTP redirects before credentials
can be forwarded. Both origins must validate and match scheme, lowercase host, and effective
port; redirect user information and fragments fail closed. Endpoint origins are checked before
authorization. The ephemeral session disables cookie storage, automatic cookies, URL caches,
and ambient credential storage. Request and total resource timeouts are capped at 30 seconds,
including non-finite timeout inputs, and cancellation reaches the underlying task. Response
bodies and arbitrary transport errors are never reflected into typed failures or diagnostics.
Offline tests use fake Keychain and transport backends, sentinel secrets, and the production
session configuration without accessing live credentials or Groundwork. Successful nonempty routines can be atomically cached under
`~/Library/Application Support/MoveBreak/GroundworkRoutineCache/`, keyed by schema, origin,
location, and duration. Offline cache labels include their timestamp and explicitly say they
were not revalidated; corrupt, absent, auth-failed, malformed, unavailable, live-empty, and
unconfigured states remain distinct. Live empty results are never replaced by cached or
bundled content. No routine refresh occurs at startup or from the audio polling loop.

Local session data lives under `~/Library/Application Support/MoveBreak/`. The directory is
created or tightened to mode `0700`; live history, outbox (including receipts), and cache
files are tightened to `0600` before access. `PrivateFileStore` walks directories using
`openat` with `O_NOFOLLOW`, pins the containing directory descriptor, verifies current-user
ownership and regular single-link files, removes extended ACLs, and checks all permission
changes. Only the fixed macOS `/var` and `/tmp` aliases are expanded to `/private`; other
symlink ancestors, symlink targets, hard-linked files, and special files fail closed.
Cache access also protects its MoveBreak parent. Unrelated legacy artifacts are not scanned.
Storage uses files, not a database connection pool. During initialization, each successful
directory-walk step closes the preceding descriptor; a throwing exit closes the current
descriptor. Successful initialization transfers the final directory descriptor to the store,
which keeps it valid across operations and closes it in `deinit`. `openFile` closes a newly
opened descriptor if validation or permission tightening fails. Reads, appends, and replacement
staging writes own operation-local `FileHandle` instances and close them in lexical `defer`
blocks on success and throwing exits, even if a test hook retains the handle; deallocation
cleanup remains a fallback. Cleanup errors are ignored to preserve the original operation
error. Missing reads acquire no file handle. Replacement target-validation descriptors close
immediately; staging handles close before deferred staging-file removal. Appends synchronize
the file before the directory; replacement keeps its synchronization and rename order below.
Persistence self-tests warm disposable fixtures and compare descriptor counts after store
teardown and autorelease-pool drainage across 20 iterations each of success, missing reads,
symlink rejection, directory rejection, partial-write failure, rename failure, and invalid
initializer ancestors.
Atomic updates use exclusive `0600` staging files in the pinned directory, synchronize before
`renameat`, then synchronize the directory. Failed staging/rename operations remove only the
temporary file; malformed outbox/cache originals are preserved. A post-rename sync failure
reports failure even though the replacement may already be visible. Reads and writes surface
boundary failures through throwing APIs, cache corrupt states/save diagnostics, and completion
callbacks. This protects against other users and path indirection, not malicious code already
running as the same user (which can alter owned directories or permissions).
`sessions.jsonl` is append-only local history and is synchronized before acknowledgement or
network work. A failed append is truncated back to the previous length, and an append after an
unterminated line starts a new one. An undecodable line stays in place: it does not block saving
(the duplicate check skips it), but launch recovery still refuses the whole history. New records embed the structured completion, stable client UUID, and destination
origin; missing optional fields keep old JSONL lines readable and prevent historical upload.
`groundwork-outbox-v1.json` is replaced atomically and contains origin-bound work plus a durable
receipt ledger. Launch reconciliation repairs a crash between history and outbox writes without
reinterpreting or touching the legacy `pending-sync.json` Notion queue. A validated matching
receipt removes work and records its UUID; a lost response safely retries the same UUID.

Network/429/5xx failures use bounded exponential backoff with jitter and honor `Retry-After`.
Authentication pauses until explicit retry after reconfiguration; permanent 400/409 and malformed
responses remain visible without a tight loop. The menu counts each item once, as pending or failed, and
provides explicit retry, greyed out when there is nothing to retry. Unconfigured records bind only on that explicit action; records already bound to
another origin are never reassigned. Legacy Notion files, preferences, and Keychain items are left
on disk but no active code reads, writes, or uploads them.

## Automatic-update trust boundary

For a certificate-signed normal launch, the updater checks the latest GitHub release for
`mkny13/movebreak` immediately and every 24 hours. Ad-hoc builds and builds without a leaf
signing certificate do not start automatic checking or installation; the one-shot CLI check
applies the same gate. Before staging a candidate it requires all of the following:

- a newer, well-formed release tag and exactly named `MoveBreak.app.zip` asset;
- an HTTPS GitHub release URL for the expected repository, tag, and asset;
- a release-provided SHA-256 digest matching the downloaded archive;
- extraction inside a canonical, mode-`0700`, random application-support staging directory,
  with the regular archive path, extracted tree, bundle, and all symlinks contained there;
- matching bundle identifier, executable shape, and release/bundle version;
- strict code-signature verification and the same leaf signing certificate as the running
  app.

The production subprocess surface is a closed command set containing only `/usr/bin/ditto`,
`/usr/bin/codesign`, and `/usr/bin/xattr`. Each command uses a fixed absolute executable, an
explicit argument array with option parsing terminated before paths, and an empty environment;
no shell or PATH lookup evaluates downloaded input. Quarantine is removed without following
symlinks and only after all checks pass. The updater removes abandoned staging directories at
the next staging attempt.
Replacement targets the running bundle's actual location and relaunches only when detection
is unpaused and idle and no prompt, routine, or editor panel is visible. A validation failure
leaves the installed bundle untouched. A reported replacement failure does not relaunch and
is retried from the staged candidate at a later safe moment, at least an hour after the failure.
A staged app is forgotten when a newer release starts staging, when its files are gone, or once it
has been swapped in, so a later check can stage again. Installs never stop or move the daily check.

Subprocess stdout and stderr use synchronously owned, nonblocking pipes and retain at most 1 MiB
per stream while continuing to drain excess output. The runner waits with
`poll(2)` for pipe readiness or the next timeout, SIGTERM, or SIGKILL deadline, alternating the
first stream drained on each wake to avoid starvation. A short maximum wait also rechecks direct
child exit when a descendant incorrectly inherits a pipe writer. Cleanup performs a final
nonblocking drain and sends a final SIGKILL if the direct child remains live, so inherited writers
cannot turn process completion into an unbounded EOF wait and no asynchronous pipe callback can
outlive the returned result.

## Security-surface review gate

`scripts/check_security_surface.sh` is an offline, standard-library-only Python 3 gate
invoked through Bash before any other build helper or compilation, so changed helper
hashes are rejected before those scripts can execute. The build runs its `--self-test`
fixtures as well.
It checks the working tree, including ignored/untracked inputs, excluding only `.git` and
the generated root `build/` and `MoveBreak.app/` trees. Symlinks, unexpected Swift inputs,
package manifests/lockfiles, environment files, vendored roots, and additional executable
scripts/libraries fail closed. The architecture module inventory remains the ownership
source of truth; the compiler receives a NUL-delimited Git-tracked array, never a shell glob.

The approved runtime imports are Apple's AppKit, SwiftUI, Foundation, CoreAudio, Security,
CryptoKit, and Darwin. Build/release tooling consists of macOS/CommandLineTools Bash,
Python 3 (standard library), Git, swiftc, xcrun, and the fixed system utilities present in
the reviewed scripts/workflow (including codesign, plutil, security, ditto, and xcode-select).
Runtime updater subprocesses remain the fixed `/usr/bin/ditto`, `/usr/bin/codesign`, and
`/usr/bin/xattr` invocations described above; browser inspection uses reviewed AppleScript.
No package manager, downloaded installer, third-party runtime, or environment-file loader
is approved.

The Claude Code guard hook `.claude/hooks/guard_build_artifacts.py` is a hash-pinned reviewed
surface in `APPROVED`. It is standard-library Python run as a `PreToolUse` hook (registered in
`.claude/settings.json` for `Edit|Write|MultiEdit|NotebookEdit`); it exits 2 for paths in or
equal to `MoveBreak.app/` and `build/` after resolving symlinks and `..`, and fails open
(exit 0) on malformed input or any error. The user-only `/build-test` skill
(`.claude/skills/build-test/SKILL.md`, `disable-model-invocation: true`) runs
`./scripts/build_app.sh` and forbids GUI driving unless the machine is idle or 00:00-06:00.

`APPROVED` stores SHA-256 digests of the complete scripts and workflows, so new commands,
indirect download/execute sequences, alternate workflows, permission changes, or secret
references cannot slip through a partial shell/YAML parser. The workflows' reviewed Actions
are full commit SHA pins with human-readable version comments. Verification in
`.github/workflows/build.yml` is read-only and secret-free. Only the tag-gated release job in
`.github/workflows/release.yml` has `contents: write`; a security check and then strict numeric
tag validation precede the step-scoped signing secrets. The certificate and password are
unset before building, and the ephemeral keychain is cleaned up on exit.
`scripts/stamp_version.sh <tag> <build-number> <plist>` is the only tag validator and version
stamper: it rejects any tag other than `vMAJOR.MINOR[.PATCH]`, writes
`CFBundleShortVersionString` and `CFBundleVersion` with `plutil`, and lints the result.
`release.yml` runs it on `Resources/Info.plist`; `build_app.sh` runs it only on a temporary copy,
reading back accepted tags and requiring malformed ones to fail without changing the file.
Its reviewed digest in `APPROVED` is
`c971b45b0afc9447554f95319d425ba84f30d2004fa3cd0a16be38624609a73e`.
`scripts/package_app.sh [app-path] [zip-path]` (defaults `MoveBreak.app`, `MoveBreak.app.zip`) is
the only archive command, `ditto -c -k --sequesterRsrc --keepParent`. It is pinned in `APPROVED`,
needs no secrets, and is called by both `release.yml` and the `build_app.sh`
[archive round-trip gate](#build-and-test-structure). The gate's `--self-test` fixtures run that
gate block and packaging script on a throwaway ad-hoc signed bundle: an intact one passes, and one
with a resource added after signing must fail `codesign --verify --strict`.
`.github/dependabot.yml` is also a reviewed workflow-adjacent surface: it requests weekly
GitHub Actions updates from `/`, groups minor and patch updates, and leaves major updates
ungrouped; no runtime package-manager ecosystem is configured.
The release upload action `softprops/action-gh-release` is reviewed at v3.1.1 (commit
`4b16ca36ffa01f3b44351ceb81325d21f48602d5`). The admitted #235 evidence records that the
annotated v3.1.1 tag (`9f4e577e47828b3cac2364788467c2c2707c8762`) peels to that commit; an
anonymous clone of the public upstream repository on 2027-01-01 showed the same two object IDs.
The [release notes](https://github.com/softprops/action-gh-release/releases/tag/v3.1.1) and the
[upstream v3.1.0…v3.1.1 comparison](https://github.com/softprops/action-gh-release/compare/v3.1.0...v3.1.1)
(`action.yml`, source, and the committed `dist/index.js`) were reviewed on that date. This patch
release fixes 3.1.0 regressions: it recognizes assets GitHub renamed on upload and rejects
name collisions before changing a release, checks release state after an unconfirmed publish and
retries the publish at most once on an unchanged draft, keeps verified uploads when a label update
is rate limited, and accepts booleans in any case while warning about other values. It also updates
`glob` to ^15.0.3 (padding of zero-padded range steps changes) and corrects documentation.
`action.yml` changes only descriptions: `runs.using: node24`, `dist/index.js`, inputs and the
`github.token` default are retained. Our workflow passes only the literal `MoveBreak.app.zip`
to `files`, with no boolean inputs, range glob or `repository` override (so the upstream
known limitation for renamed repositories does not apply), and its per-tag concurrency still
serializes publishers. No runner, input, or credential migration is indicated. MoveBreak executes
the committed bundle and installs no npm dependencies. The minified bundle was not rebuilt from
source, and its renamed identifiers limit review granularity; comparing the two bundles found no
new literal URL hosts or `process.env` names. This is not a full behavioral or dependency
security audit.
The release boundary is unchanged: the `MoveBreak.app.zip` input, `github.token` binding,
tag validation, permissions, step-scoped signing secrets, and ephemeral-keychain cleanup.
Offline verification checks the exact workflow digest and rejection fixtures, but does not
execute the upstream action, production signing, or release publication. Live upload behavior
remains outside this maintenance verification; no release is published to test the update.
`FRAMEWORKS` and `SWIFT_PRIMITIVES` separately constrain runtime imports and reviewed
process/AppleScript primitive lines, including their ordering and multiplicity.

For an intentional surface change, review the entire changed script/workflow and any new
Action commit, confirm tag validation precedes secret access and verification stays read-only,
and document the new dependency/tool or trust boundary here in the same change. Then edit
the gate's explicit allowlists: compute file digests with `shasum -a 256 PATH`, update only
the reviewed entries in `APPROVED`, and update runtime import/primitive entries if needed.
New dependency types also require a deliberate policy change to the rejection rules. There
is no automatic baseline regeneration or bypass switch. Run the gate, `--self-test`, and
the complete build before committing. Even cosmetic script/workflow edits require a digest
update; this conservative tradeoff keeps the small executable configuration reviewable.
The gate is a drift detector, not a proof against malicious Swift obfuscation or a reviewer
who approves an unsafe allowlist change. Its own implementation and allowlist require code
review like the build entrypoint itself.

GitHub branch protection on the default branch `main` requires the `verify` status check
from `.github/workflows/build.yml`; squash merging is enabled. Required pull request
reviews are unset (`null`), and no signature, deployment, or pull-request ruleset requirements
are configured, preserving Mahler's automated conductor merges (D18). Status checks require
the branch to be up to date (`strict: true`), administrator enforcement is active
(`enforce_admins: true`), and push restrictions are unset. Force pushes (`allow_force_pushes: false`)
and branch deletion (`allow_deletions: false`) remain disallowed. This enforces automated
test verification for all contributors including administrators, without requiring human review.
These settings live in GitHub, not in the checkout. The practices audit currently reports
branch protection as `unknown` and cannot establish this live configuration; the documented
settings are verified by the 2026-11-04 owner verification (`gh api repos/mkny13/movebreak/branches/main/protection`
on `50779f5ee19e31b6b2c9322a2fe6f9864a678aea`), read-only live GitHub API checks, and a passing
`./scripts/build_app.sh`. Passing `verify` does not publish a release or grant signing-secret access:
release packaging and publication remain confined to the tag-gated release job described above.

### Security audit #72 verification

Verified on 2026-10-11 UTC (2026-10-10 America/New_York) for [#103](https://github.com/mkny13/movebreak/issues/103),
against source revision `599e9fc74dfdde12572ae515e4191dda86eb44fd` plus this report-only
change. Host: macOS 26.6.2 (25G83), Apple Swift 6.4 (`swiftlang-6.4.0.34.1`,
`clang-2100.3.34.1`), arm64; build target remains macOS 14.4.
The six rows below correspond to the completion criteria in [#72](https://github.com/mkny13/movebreak/issues/72).

| Criterion | Source and verification evidence | Result / scope |
|---|---|---|
| Child merge provenance | #73 → [PR #79](https://github.com/mkny13/movebreak/pull/79), `66a43de9fc7b6f6d6d5cdd292b5506f0a85702fd`; #74 → [PR #82](https://github.com/mkny13/movebreak/pull/82), `28daa2459b8f3a6de62013d82b02d7183ade07a5`; #75 → [PR #77](https://github.com/mkny13/movebreak/pull/77), `7cc761ab6d789cf2ab12c711c9f66aeb3164d5cc`; #76 → [PR #78](https://github.com/mkny13/movebreak/pull/78), `d50abcb20e013147fb8ca3173b03d464ba673cff`. | `git merge-base --is-ancestor <merge-sha> 599e9fc74dfdde12572ae515e4191dda86eb44fd` exited 0 for each of the four commits. This verifies inclusion, not merely issue closure. |
| Credentials | [GroundworkSetup.swift](Sources/MoveBreak/GroundworkSetup.swift) `execute` / `validateBaseURL`, [GroundworkClient.swift](Sources/MoveBreak/GroundworkClient.swift) `configured`, `authorizedRequest`, `GroundworkOrigin` and `GroundworkURLSessionTransport.redirectedRequest`, and [Keychain.swift](Sources/MoveBreak/Keychain.swift). [GroundworkSelfTests.swift](Sources/MoveBreak/GroundworkSelfTests.swift) `runBoundaryCases`, `runSetupCases` and request cases check HTTPS-or-explicit-loopback URLs, exact-origin Keychain isolation and Authorization headers, cross-origin/port and downgrade rejection, disabled ambient credentials/cookies/cache, and sentinel-free response/transport/setup errors and preferences. [SecuritySelfTests.swift](Sources/MoveBreak/SecuritySelfTests.swift) `runSecretRedactionCases` checks typed Keychain error redaction and terminal echo suppression. | Offline fake Keychain, injected transport and isolated preferences exercise the credential boundary; no production credential or live service is read. |
| Private storage | [PrivateFileStore.swift](Sources/MoveBreak/PrivateFileStore.swift) `protect`, `openFile`, `append`, `replace` back [SessionLogger.swift](Sources/MoveBreak/SessionLogger.swift), [GroundworkOutbox.swift](Sources/MoveBreak/GroundworkOutbox.swift) and [GroundworkRoutineCache.swift](Sources/MoveBreak/GroundworkRoutineCache.swift). [PersistenceSelfTests.swift](Sources/MoveBreak/PersistenceSelfTests.swift) `runPermissionCases`, `runDurabilityAndRecoveryCases`, `runFileBoundaryCases` check 0700 directories, 0600 history/outbox/receipt data, existing-mode tightening, symlink/hard-link/FIFO/directory rejection, ancestor indirection, and original-byte preservation on partial-write, rename and permission failures. [GroundworkSelfTests.swift](Sources/MoveBreak/GroundworkSelfTests.swift) `runCacheCases` checks private cache modes, corrupt-file preservation and symlink rejection without changing the destination. | Disposable filesystem fixtures exercise the shared file primitive and its consumers; no personal history, receipts or cache is accessed. |
| Updater execution | [ProcessRunner.swift](Sources/MoveBreak/ProcessRunner.swift) `UpdateToolCommand.invocation` fixes `/usr/bin/ditto`, `/usr/bin/codesign`, `/usr/bin/xattr`, structured arguments with `--` before paths, and empty environments; `ProcessRunner` assigns these directly to Foundation Process. [Updater.swift](Sources/MoveBreak/Updater.swift) orders archive/digest, extraction/tree, metadata, signature and signer checks before quarantine removal/replacement, using [UpdateSecurity.swift](Sources/MoveBreak/UpdateSecurity.swift) and [UpdateValidation.swift](Sources/MoveBreak/UpdateValidation.swift). [UpdateSelfTests.swift](Sources/MoveBreak/UpdateSelfTests.swift) `runUpdateTrustCases` checks hostile path strings remain arguments, fixed tools/environment, symlinked archives, escaped trees, digest/metadata/signer mismatch and strict-signature timeout rejection; `runProcessRunnerCases` exercises bounded output, timeout and pipe cleanup. | Command-construction assertions and offline trust fixtures cover fail-closed decisions; these are not a live signed-release installation. Existing updater timing assertions are unchanged. |
| Pre-compilation drift gating | [check_security_surface.sh](scripts/check_security_surface.sh) `fixtures` rejects mutable Action references, write permissions, verification secrets, release-validation changes, tracked/ignored manifests, vendor roots, untracked Swift, download-to-shell, runtime dependencies and new process primitives. Full-file `APPROVED` hashes cover release-secret scope as well as workflow changes. [build_app.sh](scripts/build_app.sh) invokes the gate and negative fixtures before helpers and compilation, then compiles the NUL-delimited tracked source inventory. [build.yml](.github/workflows/build.yml) stays read-only with explicit self-test; [release.yml](.github/workflows/release.yml) validates tags and gates before step-scoped signing secrets, unsets them before build, and cleans the temporary keychain. | Standalone gate passed all 20 emitted checks, including explicit-self-test ordering/failure-propagation fixtures. This is offline drift detection, not execution of the credentialed release workflow or proof against unsafe reviewed allowlist changes. |
| Combined verification | Commands and measured results below exercise all five suites, documentation gates and the ad-hoc packaged build together. | Results recorded below; production service, GUI and release deployment remain outside this offline audit. |

Verification commands (run from the repository root, with no health environment overrides
or explicit maximum-seconds override):

```bash
./scripts/check_security_surface.sh --self-test
./scripts/build_app.sh
./build/MoveBreak --self-test
./scripts/test_health.sh --runs 5 --timeout 120 --max-slowdown 3 --grace-seconds 5
```

All four commands exited 0 on their first attempt; no failed attempts or relaxed limits.
The security gate reported 20 passing checks. The packaged build passed security fixtures,
canonical agent context, tracked architecture inventory, documentation links/public CLI
coverage and its self-test, then assembled and ad-hoc signed `MoveBreak.app`.
`codesign --verify --strict MoveBreak.app` also succeeded; `codesign -dv MoveBreak.app`
reported `Signature=adhoc` and `Identifier=com.mike.movebreak`.

The separate self-test reported **5 suites, 447 cases, 0 failures in 5.985s**:
detection 80 (0.011s), security 110 (0.701s), persistence 52 (1.180s),
update 102 (4.058s), groundwork 103 (0.033s), each with zero failures.
The health command passed **5/5 runs**, preserving that exact suite/case inventory with
zero failures and no unexpected stderr/runtime diagnostics. Run durations were 6.019s,
6.223s, 5.797s, 6.084s and 6.006s. Its derived limit was 23.057s
(3 × 6.019s baseline + 5s grace), with the unchanged 120s watchdog;
slowest suite was update in run 1 (4.296s), slowest complete run was run 2 (6.223s).

No manual checks remain for this bounded offline verification. Live Groundwork behavior,
production Keychain access, GUI interaction, certificate-signed release installation and
post-merge evidence were not exercised or claimed; the conductor owns shipping and
post-merge tracking. The evidence change does not alter runtime code, tests or limits.

### Tooling security audit #128

Audited 2026-11-13 against base revision `79f84b0` plus this change (macOS 27.2.1). Scope is
offline: file inventory, imports and configuration inspection. No local secret file was read, no
credentialed release ran, and no online vulnerability-database scan was performed, so this is a
drift/inventory audit and **not** CVE clearance.

| Area | Reviewed files | Evidence | Result |
|---|---|---|---|
| Environment/secret-file exclusion | `scripts/check_security_surface.sh` (`METADATA`, `check`), `.gitignore` | New temp-repo fixtures with synthetic bytes: root `.env`, nested `.env.local`, ignored `.env.production` (via `.git/info/exclude`), tracked `.env.test`; each asserts its actual Git state and rejection by the environment-file rule, then a clean fixture passes. | Pass. Finding (low): repo `.gitignore` has no `.env*` entry; the gate rejects such files in the working tree, but a stray `.env` could still be committed if the gate is skipped. Proposed: add `.env*` to `.gitignore`. |
| Subprocess argument boundaries | `scripts/*.sh`, `.claude/hooks/guard_build_artifacts.py`, the gate's Python | The only Python `subprocess.run`/`check_output` calls are in the gate, use list arguments, no `shell=True`, and only fixed `git`/`bash` plus temp paths; the hook runs no subprocess. Shell scripts are hash-pinned. | Pass. |
| Allowlists and denial cases | gate `SWIFT_PRIMITIVES`, `APPROVED`, existing negative fixtures | Added process primitives, untracked Swift, runtime imports, download-to-shell and mutable Actions are rejected. Limited: the gate file itself is exempt from `APPROVED` (it is the verifier) and is protected only by review; the build-artifact hook is advisory and fail-open (any error exits 0), not an authorization boundary. | Pass with limits. |
| Workflow permissions and release secrets | `.github/workflows/build.yml`, `release.yml` | `contents: read` by default; `contents: write` only in the release job; `MACOS_CERT_P12`/`MACOS_CERT_PASSWORD` referenced only in release steps. Configuration inspected only; no secret values obtained. | Pass. |
| Dependency inventory and pinned Actions | `Sources/MoveBreak/*.swift` imports, `Resources/Info.plist`, `dependabot.yml` | Runtime frameworks: AppKit, SwiftUI, Foundation, CoreAudio, Security, CryptoKit, Darwin; no third-party runtime dependency or manifest. Two Action pins: `actions/checkout@3d3c42e5...` and `softprops/action-gh-release@4b16ca36...` (v3.1.1; full SHAs); Dependabot covers `github-actions` weekly. | Pass (offline inventory only). |

Verification at `79f84b0` plus this change: `./scripts/check_security_surface.sh --self-test`
exit 0 (25 PASS lines), `./scripts/build_app.sh` exit 0, `./build/MoveBreak --self-test` exit 0
(5 suites, 927 cases, 0 failures). Incidental fix: the "isolated UserDefaults domain is removed"
self-test failed 3 times on macOS 27 because `persistentDomain(forName:)` returns an empty
dictionary rather than nil after removal; the check now accepts nil or empty.

### Health pass #113 verification

Verified on 2026-10-26 UTC (2026-10-25 America/New_York) for
[#120](https://github.com/mkny13/movebreak/issues/120), against source revision
`615f96333f54f5de97adcdd4026d8b71e86729c3`. Host: macOS 26.6.2 (25G83),
Apple Swift 6.4 (`swiftlang-6.4.0.34.1`, `clang-2100.3.34.1`), arm64;
build target remains macOS 14.4. The four rows match the parent
[#113](https://github.com/mkny13/movebreak/issues/113) completion criteria.
`git merge-base --is-ancestor <merge-sha> 615f96333f54f5de97adcdd4026d8b71e86729c3`
exited 0 for each merge SHA below; none requires supersession.

| Criterion | Source and verification evidence | Result / scope |
|---|---|---|
| #114 merged with concrete transport lifetime regressions | [PR #119](https://github.com/mkny13/movebreak/pull/119), `615f96333f54f5de97adcdd4026d8b71e86729c3`. [GroundworkClient.swift](Sources/MoveBreak/GroundworkClient.swift) uses an independent redirect delegate, creates the session only on first send, and calls `invalidateAndCancel` during teardown, as described under Configuration, credentials, and persistence above. [GroundworkSelfTests.swift](Sources/MoveBreak/GroundworkSelfTests.swift) `runTransportLifetimeCases` loops over `completed`, `failed`, `cancelled`, `abandoned`, and `never-started`, checking weak transport/session references, expected callbacks and configuration counts with bounded three-second waits. | Pass. “Real transport” means concrete `GroundworkURLSessionTransport` with an offline stub `URLProtocol` intercepting every request, not a live server. Never-started transports create no session; abandonment also exercises teardown cancellation. |
| #115 merged with seven warmed descriptor-baseline groups | [PR #118](https://github.com/mkny13/movebreak/pull/118), `b9feff08dc04a29a1c32bb774cca0051e41afa7d`. [PrivateFileStore.swift](Sources/MoveBreak/PrivateFileStore.swift) closes operation-local handles in lexical `defer` blocks; the ownership details are recorded above. [PersistenceSelfTests.swift](Sources/MoveBreak/PersistenceSelfTests.swift) `runDescriptorLifetimeCases` covers `success`, `missing`, `symlink`, `directory`, `partial write`, `rename`, and `initializer`. Each scenario runs once in an autorelease pool to warm up, captures its own baseline, runs **20 more iterations** in individual autorelease pools, then requires exact before/after equality after store teardown. [SelfTestSupport.swift](Sources/MoveBreak/SelfTestSupport.swift) `openFileDescriptorCount` scans `0..<getdtablesize()` using `fcntl(F_GETFD)`, counting descriptors unless the result is -1 with `EBADF`. | Pass for all seven groups. Retained-handle tests additionally prove lexical close on success and throwing exits; failure fixtures preserve original bytes and reject unsafe targets. No iteration or baseline gap found. |
| #116 merged with overload removal and one ordered drain path | [PR #117](https://github.com/mkny13/movebreak/pull/117), `5ede521282422666362870b87c7bf3f8bed15339`. `grep -rn "run(executable:" Sources/` returns only two instance calls in [UpdateSelfTests.swift](Sources/MoveBreak/UpdateSelfTests.swift). Inspection of multiline declarations in [ProcessRunner.swift](Sources/MoveBreak/ProcessRunner.swift) confirms the static executable/arguments/timeout overload is absent; the instance overload remains. One private `StreamState` implementation serves the alternating ordered stream loop and final drain through `drainAvailable`. | Pass. The merge commit's lexical decision counts are reproduced below: run 21 → 14, new StreamState 4, combined 18 < 21. These are attributed recorded counts, not an independent recount. |
| Combined revision passes build and self-test without weakened assertions | `./scripts/build_app.sh` exited **0**, including security fixtures, agent-context and architecture inventory checks, documentation links/CLI coverage, full self-test, packaging and ad-hoc signing. The separate `./build/MoveBreak --self-test` exited **0**: **5 suites, 927 cases, 0 failures** (7.585s). Review of `git diff 1079dba..615f963 -- Sources/MoveBreak/*SelfTests.swift` found only additions: Groundwork +90/-0, Persistence +109/-0, Update +25/-0; no removed or loosened pre-existing security/lifecycle assertions and no removed `reporter.check` lines. | Pass. Build suppresses successful self-test output; the explicit run supplies the measured totals. An initial premature standalone invocation exited 127 because compilation had not yet produced the binary; the completed run above is the verification evidence. No thresholds, assertions, sources or tests were changed for this report. |

Decision-count table from [commit 5ede521](https://github.com/mkny13/movebreak/commit/5ede521282422666362870b87c7bf3f8bed15339):
the same lexical method compares instance `run(invocation:timeout:)` at `b746316`
with the refactor, excluding comments and quoted strings, counting each listed
decision once (optional type markers and `try?` are not ternaries).

| Scope | if | guard | for | while | switch case | catch | ternary | && / \|\| | Total |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Before run | 13 | 0 | 0 | 1 | 0 | 1 | 3 | 3 | 21 |
| After run | 6 | 0 | 3 | 1 | 0 | 1 | 2 | 1 | 14 |
| New StreamState | 2 | 0 | 0 | 0 | 0 | 0 | 1 | 1 | 4 |

Combined after: **18**, down from **21**; existing helper bodies are unchanged
according to the recorded comparison. No manual checks or unsupported criteria remain
for this bounded offline verification. Live Groundwork, GUI interaction and release
deployment were not exercised; the conductor owns shipping and post-merge evidence.

### Health pass #145 combined verification

Verified 2026-11-28 UTC for [#152](https://github.com/mkny13/movebreak/issues/152)
on combined source revision `a8537bd68951da57742f563dd9c02515c358eb9b`, with runtime and
test sources unchanged during the three sequential checks. This evidence-only change leaves runtime,
tests, assertions, thresholds, and the five-suite manifest unchanged.

Each command below exited **0**, proving inclusion rather than relying on issue closure:

```text
git merge-base --is-ancestor c79ef079d18a79ef5dbf7afa89179eff65717e2d a8537bd68951da57742f563dd9c02515c358eb9b
git merge-base --is-ancestor 7ccc00255afd42f9f6da94896026c396963de6c6 a8537bd68951da57742f563dd9c02515c358eb9b
git merge-base --is-ancestor a8537bd68951da57742f563dd9c02515c358eb9b a8537bd68951da57742f563dd9c02515c358eb9b
```

| Child / merge | Named implementation and focused test evidence |
|---|---|
| #146 / [PR #151](https://github.com/mkny13/movebreak/pull/151), `a8537bd68951da57742f563dd9c02515c358eb9b` | [SelfTestSupport.swift](Sources/MoveBreak/SelfTestSupport.swift): `SelfTestOwnedDescriptor`, `SelfTestCapturePipe`, and `captureOutput` assign each pipe endpoint and saved standard descriptor one owner with lexical `defer` cleanup and idempotent close. [SecuritySelfTests.swift](Sources/MoveBreak/SecuritySelfTests.swift): `CaptureScenario`, `exerciseCapture`, and `runOutputCaptureOwnershipCases` cover successful capture, stderr-pipe creation failure, standard-descriptor duplication failure, stdout/stderr redirect failure, throwing body, and captured-stream read failure. Each scenario warms once, then runs 20 iterations in individual autorelease pools and requires exact before/after descriptor-count equality. Both redirect targets are attempted in every redirect iteration; duplication fails on stderr after stdout was saved, and read failure is injected at stdout. All six baseline checks and outcome/stream-restoration checks passed. |
| #147 / [PR #150](https://github.com/mkny13/movebreak/pull/150), `7ccc00255afd42f9f6da94896026c396963de6c6` | [AppDelegate.swift](Sources/MoveBreak/AppDelegate.swift): `LaunchMode.init(arguments:)` selects normal, prompt demo, PT demo, or builder demo. [DetectionSelfTests.swift](Sources/MoveBreak/DetectionSelfTests.swift) `runLaunchModeCases` has seven rows: empty arguments, each of the three demo flags, PT over prompt, PT over builder, and prompt over builder. Every row runs forward and reversed (14 passing assertions). Inspection of the merge diff confirms `applicationDidFinishLaunching` retains common `setUpControlSurfaces` (status item, recovery/retry, notification observer, remote control) before the unsupported guard and `reportUnsupported` return. `presentDemo` retains 0.3-second main-queue presentation and callback wiring, without polling/updater startup; `startNormalRuntime` retains main-thread prompt dispatch, callbacks, polling, safe-install predicate, and updater start. Startup preservation is source/diff evidence, not a GUI execution claim. |
| #148 / [PR #149](https://github.com/mkny13/movebreak/pull/149), `c79ef079d18a79ef5dbf7afa89179eff65717e2d` | [Updater.swift](Sources/MoveBreak/Updater.swift): four stages are `prepareSecureWorkspace`, `downloadAndValidateArchive`, `extractAndValidateBundle`, and `verifyTrustAndRemoveQuarantine`; private `downloadAndVerify(operations:)` defers failure cleanup and retains success. `productionStageOperations` supplies the fixed production trust checks. [UpdateSelfTests.swift](Sources/MoveBreak/UpdateSelfTests.swift) `runStagingOrderCases` uses `Updater.runStagingFixture` through the same orchestration. Six outcomes cover download, archive/digest, extraction/tree, bundle/signing, quarantine, and success: ten injected failure points plus success, each checking exact order/stop, cleanup once on failure or zero on success, returned URL, and actual directory/bundle lifetime (33 passing assertions). Expected order is prepare → download → archive → digest → extract → tree → removeArchive → containment → metadata → signature → continuity → quarantine. |

Commands ran sequentially on that same source revision, with stdout, stderr, and exit codes
captured separately in local ignored `build/verify-152/` files:

| Command | Exit | Stderr / result |
|---|---:|---|
| `./scripts/build_app.sh` | 0 | Security/context/inventory/docs checks, compilation, self-test, packaging and ad-hoc signing passed. Stderr was exactly `MoveBreak.app: replacing existing signature` (44 bytes), the expected `codesign --force` diagnostic; no unexpected diagnostics. |
| `./build/MoveBreak --self-test` | 0 | Empty stderr; 5 suites, 1,031 cases, 0 failures, 7.006s. |
| `MOVEBREAK_HEALTH_RUNS=5 ./scripts/test_health.sh` | 0 | Empty stderr; 5/5 runs passed with the same ordered suite/case inventory and zero failures; no unexpected stderr or warning diagnostics. |

Explicit self-test order matches [SelfTest.swift](Sources/MoveBreak/SelfTest.swift) and the
unchanged health-script manifest:

| Suite (in order) | Cases | Failures |
|---|---:|---:|
| detection | 94 | 0 |
| security | 137 | 0 |
| persistence | 506 | 0 |
| update | 166 | 0 |
| groundwork | 128 | 0 |
| **Total** | **1,031** | **0** |

Health run times were 7.067s, 7.251s, 7.108s, 6.868s, and 6.666s, each with
1,031 cases. The unchanged watchdog was 120s; the relative limit was 26.201s
(3 × baseline + 5s grace). Slowest suite: update, run 1, 5.010s.

Scope is bounded offline evidence: injected descriptor failures, pure launch selection,
source comparison of startup paths, and temporary staging fixtures. No GUI/Automation,
live Groundwork or release calls, signed-release installation, credentials, or user data
were exercised. No runtime/test changes or new tests were needed for this documentation-only
verification. The conductor owns publishing the saved commit and post-merge evidence.

### Runtime boundary audit #126/#127

Audited on 2026-11-13 UTC for [#127](https://github.com/mkny13/movebreak/issues/127) (part of
[#126](https://github.com/mkny13/movebreak/issues/126)) against source revision
`dea1ed83c7cf7c947a3b7981e0293506c56deea4` plus this report-only change. The historical #72 evidence above is
preserved unchanged. This is an offline audit using fake credentials, temporary data and injected
transports; no production Keychain item, preference, history or live endpoint was read. It reports
results for the reviewed revision and does not claim the product is free of vulnerabilities.
"Unpooled URLs" is read as `URLSession` lifetime/reuse (correctness, not performance) plus outbound
origin validation; "denial lists" as `ignoredApps` precedence and explicit rejection of unsupported
browser targets. No generic remote deny-list service exists or is proposed.

| Row | Source symbols and named tests | Result | Limitations |
|---|---|---|---|
| Credential input, storage, redaction | `SecretInput.readSecret` (no echo, stdin only), `Keychain` origin-bound accounts, `GroundworkSetup.execute`/`validateBaseURL`. `SecuritySelfTests.runSecretRedactionCases` (PTY echo suppression, KeychainError descriptions), `GroundworkSelfTests.runSetupCases`/`runBoundaryCases`. | Pass. No `.env` loader exists (the security gate rejects environment files); tokens never reach argv, preferences or errors in fixtures. | The "CLI argument rejected" loop in `runSecretRedactionCases` asserts a prefix check on its own literals, not production parsing (finding F1). Fake Keychain only. |
| URL origin, redirect, session reuse | `GroundworkOrigin`, `GroundworkClient.authorizedRequest`, `GroundworkURLSessionTransport.redirectedRequest` (ephemeral session created on first send, `invalidateAndCancel` on teardown). `GroundworkSelfTests.runBoundaryCases`, `runTransportLifetimeCases`. Diagnostic URLs: `URLDisplay.sanitize` with new table-driven `runSecretRedactionCases` fixture (userinfo, query, fragment, port, deep-path sentinels). | Pass for HTTPS-or-loopback, exact origin, cross-origin/downgrade redirect refusal and bounded session lifetime. Diagnostics: pass for userinfo/query/fragment/port/deep path. | Default output is host-only (F2 resolved); full URLs appear only with explicit `--verbose`. Stub `URLProtocol`, no live server. |
| Private files, link defenses | `PrivateFileStore.protect/openFile/append/replace` backing `SessionLogger`, `GroundworkOutbox`, `GroundworkRoutineCache`. `PersistenceSelfTests.runPermissionCases`, `runFileBoundaryCases`, `runDescriptorLifetimeCases`; `GroundworkSelfTests.runCacheCases`. | Pass: 0700/0600 modes, symlink, hard-link, FIFO and directory rejection, descriptor stability. | Same-user processes and root can still read the files; temporary directories only. |
| Updater trust, process arguments/environment | `UpdateToolCommand.invocation` (fixed `/usr/bin/ditto`, `codesign`, `xattr`; `--` before paths; empty environment), `Updater`, `UpdateSecurity`, `UpdateValidation`. `UpdateSelfTests.runUpdateTrustCases` section 6 plus new 6b hostile-path matrix: ten names (space, leading hyphen, `--version`, quote, newline, `;`, `$()`, backtick, `|&><*?[]`, `~$HOME`) times all three commands assert exact executable, argument boundaries and empty environment without running them. | Pass. No shell is involved; `Process` receives an argv array. | Command construction is asserted, not executed; no signed-release installation was exercised. |
| Browser allowlist, ignored-app precedence | `BrowserTabInspector.Dialect(bundleID:)`/`isBrowserSupported` (fixed per-dialect AppleScript, no interpolation of bundle IDs or URLs), `SessionDetector` filtering via `BundleIdentity.belongs(_, to: ignoredApps)`, `Preferences`. `SecuritySelfTests.runIgnoredAppsPrecedenceCases`, `runUnsupportedBrowserCases`, `runHostBoundaryCases`. | Pass: unsupported browsers return `.unknown` without running a script; ignored apps win. | Behavior of real browsers and Automation grants is not exercised. |
| Same-user remote commands, Automation | `RemoteControl.Command` (`show`, `quit`, `pause`) over `DistributedNotificationCenter`; `NSAppleEventsUsageDescription` in `Resources/Info.plist`. Inspected only; no dedicated test. | Limited: same-user trust boundary, no new privilege. | Any same-user process can post these three notifications (finding F3). Automation consent is prompted by macOS and was not triggered. |

Findings (none block this audit; remediation is proposed for conductor triage, not implemented):

- **F1, low, test quality.** Reproducer: read `runSecretRedactionCases` section 4; each flag passes
  because `flag.hasPrefix(...)` is evaluated on the literal itself. Boundary: CLI secret-argument
  rejection. Fix: call the production argument parser and assert it exits non-zero, or delete the claim.
- **F2, low, diagnostic privacy. Resolved:** `URLDisplay.sanitize` now returns the host only; the only
  remaining disclosure is the explicit `--verbose` opt-in. Original reproducer: `URLDisplay.sanitize("https://example.test/SENTINEL/x")`
  returns `example.test/SENTINEL/…`. A secret placed in the first path segment (for example a capability
  URL) would appear in `--diagnose` output and session reasons. Fix applied: default to host only (no
  allowlist).
- **F3, info, same-user IPC.** Reproducer: `DistributedNotificationCenter` post of
  `com.mike.movebreak.quit` from any same-user process quits the app. Impact is availability only.
  Fix, if desired: none required; document as accepted, or drop `quit`/`pause` from the notification
  surface.

Commands (from the repository root, revision above): `./scripts/check_security_surface.sh --self-test`
exited 0 (20 PASS lines); `./scripts/build_app.sh` exited 0; `./build/MoveBreak --self-test` exited 0
with **5 suites, 964 cases, 0 failures in 7.449s**: detection 80 (0.007s), security 117 (0.693s),
persistence 506 (1.653s), update 133 (4.955s), groundwork 128 (0.141s). The new cases are
security +7 (six redaction fixtures plus the verbose contrast) and update +30 (ten names times
three commands). The test-only defaults cleanup assertion accepts either an absent or empty
persistent domain; `removePersistentDomain` returned an empty dictionary on the local macOS
27.2.1 / Swift 6.4.2 runner. The first local build therefore failed three cleanup assertions;
after the portability correction, all three commands above passed. The PR's only observed CI run,
42582537056, was cancelled before any job steps and provided no failing log; the latest successful
main `verify` run was 41866482308 on the same `macos-14` workflow label. This audit records local
verification and does not claim a new PR CI pass.

### Combined verification #126/#135

Verified 2026-11-14 on a clean tree at revision `88a7f7a00fe6fa2034d7ccdce601947e785105dc`
(`main` containing both successors). Evidence-only; no audit, runtime or test code changed.

- [#127](https://github.com/mkny13/movebreak/issues/127) was delivered by merged PR #129 at
  `eb7d003f516e7bfe2e85773b9f8001be14c95b17`; [#128](https://github.com/mkny13/movebreak/issues/128)
  by merged PR #130 at `09cf89659df789ff6b1842bfe8ebcd930afc342b`. `git merge-base --is-ancestor`
  of each commit against the revision exited 0 and 0.
- Parent criteria 1-2 map to existing artifacts (not duplicated): the six rows, F1-F3, the URL
  redaction fixture (`runSecretRedactionCases`) and the ten-name times three-command hostile-path
  matrix (`runUpdateTrustCases` 6b) in "Runtime boundary audit #126/#127"; the five rows and the root,
  nested, ignored and tracked environment-file fixtures in "Tooling security audit #128".
- Commands, run sequentially from the repository root: `./scripts/check_security_surface.sh --self-test`
  exit 0 (25 PASS lines); `./scripts/build_app.sh` exit 0; `./build/MoveBreak --self-test` exit 0
  with **5 suites, 967 cases, 0 failures in 7.554s**.
- Confirmed findings: runtime F1 (low, CLI secret-argument test asserts its own literals), F3 (info,
  same-user notification IPC availability) and tooling low gap (no `.env*` in `.gitignore`); each has
  a safe offline reproducer and proposed remediation in its section. F2 is resolved. Passing
  controls: all other rows marked Pass. Unverified limitations: offline inventory, injected
  transports, command-construction assertions and configuration inspection do not verify live
  services, real Keychain behavior, Automation grants, a signed-release installation, release
  publication or current CVE clearance.

## Build and test structure

`scripts/build_app.sh` compiles the tracked, documented Swift inventory directly with `swiftc`, targeting arm64
macOS 14.4 and linking only system frameworks. It runs the CLI self-test before assembling
and ad-hoc signing the application bundle. After signing (with whichever identity was passed), the
archive round-trip gate packages the bundle with `scripts/package_app.sh` into a temporary
directory removed on exit, extracts it with `ditto -x -k`, requires
`codesign --verify --strict` to pass on the extracted bundle, and runs its binary with `--help`.
Local builds, `verify`, PR CI and the release build therefore all exercise the archive command;
`release.yml` then writes the published `MoveBreak.app.zip` with the same script.

After assembly and signing, `build_app.sh` also runs `scripts/check_login_item.sh --self-test`,
so the same check gates `verify`, PR CI, and release. It copies the login installer to temporary
plain and XML-metacharacter (`&`, `<`, `>`) checkout paths, uses a temporary `HOME`, and verifies
that a logging `launchctl` stub resolves first on `PATH` before installing and uninstalling.
It checks the calls, lints the plist, verifies its label and exact binary argument, and requires
an unescaped-ampersand plist to fail validation. No real login session is touched; the stub
cannot establish that registration works with launchd.

The self-test coordinator checks its suite
manifest and runs focused detection, persistence, credential/security, and updater suites
without requiring browser automation or network access. Each reporter records its case count;
the coordinator emits stable per-suite inventory and elapsed-time summaries plus a complete-run
total while retaining zero/nonzero process exit semantics.

The normal build gate deliberately performs one self-test run; the CI `verify` job adds a
separate explicit `./build/MoveBreak --self-test` step after the build so test execution is
reported independently (the security-surface fixtures assert that step exists).
Locally, the build gate still performs one run. The opt-in
`scripts/test_health.sh` uses that already-built executable for repeated full-suite runs and
compares their suite/case inventory to the first run. It rejects nonzero exits, unexpected
stderr or runtime warnings, missing summaries, inventory drift, watchdog timeouts, and coarse
duration regressions. Its default duration bound derives from the first-run baseline with a
generous multiplier and fixed grace period; callers can override the repeat count, timeout,
relative bound, or an explicit ceiling for slower automation hosts. The runner remains entirely
offline and reports the slowest suite and complete run.

### Shipped-artifact gate coverage audit #200

Audited on 2026-12-23 for [#200](https://github.com/mkny13/movebreak/issues/200) against revision
`ca960dd`. No workflow, build script or verify command was changed.

- **Effective `verify` command**: effective operator command: unknown; none was supplied in the
  run prompt. The operator's configuration file was not opened.
- **Repository contract** (`.mahler/project.toml`, `[verify]`): `fast` and `full` are both
  `./scripts/build_app.sh`.
- **PR CI** (`.github/workflows/build.yml`, job `verify`): `./scripts/build_app.sh`, then
  `./build/MoveBreak --self-test`.

"Built" means the gate produces the artifact; "exercised" means it runs or checks it. A SHA-256 pin
in `scripts/check_security_surface.sh` detects edits to a script or workflow and does not count as
running it. The verify column describes the repository contract, not the unknown effective operator command;
actual operator-gate coverage is unknown for every row.

**Since the audit:** [#202](https://github.com/mkny13/movebreak/issues/202) closed the version-stamp
gap (row 4 and the "Validate tag and stamp version" release step). `./scripts/build_app.sh`, and so
`verify` and PR CI, now exercises `scripts/stamp_version.sh` as described under
[Security-surface review gate](#security-surface-review-gate).
[#201](https://github.com/mkny13/movebreak/issues/201) closed the archive gap (rows 2 and 5 and the
`ditto` release step) with the archive round-trip gate described above. The tables below record
`ca960dd`.

| Artifact/target | verify | PR CI | release-only |
|---|---|---|---|
| 1. `build/MoveBreak` arm64 executable | Built: `swiftc -O … -target arm64-apple-macosx14.4 … -o build/MoveBreak` in `scripts/build_app.sh`. Exercised: `./scripts/check_documentation.sh ./build/MoveBreak` (runs `--help`) and `./build/MoveBreak --self-test`, both in that script. | Built and exercised: `./scripts/build_app.sh`, then a second `./build/MoveBreak --self-test`, in `.github/workflows/build.yml`. | Not applicable: gated before merge. `.github/workflows/release.yml` rebuilds it through `./scripts/build_app.sh "MoveBreak Signing"`. |
| 2. Ad-hoc signed `MoveBreak.app` | Built: `cp build/MoveBreak …`, `cp Resources/Info.plist …`, `codesign --force --sign "$IDENTITY" "$APP"` with identity `-` in `scripts/build_app.sh`. Exercised: uncovered; never launched or `codesign --verify`d ([#201](https://github.com/mkny13/movebreak/issues/201)). | Built: `./scripts/build_app.sh` in `.github/workflows/build.yml`. Exercised: uncovered ([#201](https://github.com/mkny13/movebreak/issues/201)). | Not applicable: `.github/workflows/release.yml` passes a certificate identity (row 3), so no ad-hoc bundle ships from a release. |
| 3. `MoveBreak Signing` certificate-signed `MoveBreak.app` | Uncovered by design: `./scripts/build_app.sh` with no argument signs ad-hoc; only the shared `codesign` line runs, with `-`. | Uncovered by design: `.github/workflows/build.yml` runs `./scripts/build_app.sh` with no identity and holds no signing secrets. | Built: `./scripts/build_app.sh "MoveBreak Signing"` in `.github/workflows/release.yml`. Exercised: uncovered; no `codesign --verify` or launch of the signed bundle. |
| 4. Version-stamped `Info.plist` (tag validation plus `plutil -replace`) | Uncovered: `scripts/build_app.sh` copies the unstamped file; `./scripts/check_security_surface.sh --self-test` only mutates the workflow text ([#202](https://github.com/mkny13/movebreak/issues/202)). | Uncovered: `.github/workflows/build.yml` runs no tag validation or stamping ([#202](https://github.com/mkny13/movebreak/issues/202)). | Built: tag regex and `plutil -replace CFBundleShortVersionString` / `CFBundleVersion` in `.github/workflows/release.yml`. Exercised: uncovered; the stamped values are never read back ([#202](https://github.com/mkny13/movebreak/issues/202)). |
| 5. `MoveBreak.app.zip` | Uncovered: `scripts/build_app.sh` creates no archive ([#201](https://github.com/mkny13/movebreak/issues/201)). | Uncovered: `.github/workflows/build.yml` creates no archive ([#201](https://github.com/mkny13/movebreak/issues/201)). | Built: `ditto -c -k --sequesterRsrc --keepParent MoveBreak.app MoveBreak.app.zip` in `.github/workflows/release.yml`. Exercised: uncovered; not extracted or verified before upload ([#201](https://github.com/mkny13/movebreak/issues/201)). |
| 6. GitHub Release publication | Not applicable: `scripts/build_app.sh` publishes nothing, and `.mahler/project.toml` `[release]` bars agents from publishing. | Not applicable: `.github/workflows/build.yml` grants only `contents: read`. | Exercised: `softprops/action-gh-release@4b16ca36ffa01f3b44351ceb81325d21f48602d5` with `files: MoveBreak.app.zip` in `.github/workflows/release.yml`. |
| 7. Login LaunchAgent plist from `scripts/install_login_item.sh` | Uncovered: `scripts/build_app.sh` never runs the installer; only its SHA-256 is pinned ([#203](https://github.com/mkny13/movebreak/issues/203)). | Uncovered: `.github/workflows/build.yml` never runs the installer ([#203](https://github.com/mkny13/movebreak/issues/203)). | Uncovered: `.github/workflows/release.yml` never runs the installer either; it first runs on the user's Mac ([#203](https://github.com/mkny13/movebreak/issues/203)). |
| 8. Other targets (x86_64 or universal, DMG/PKG, notarized build, SwiftPM/Xcode target) | Not applicable: none ships. `scripts/build_app.sh` has one `-target arm64-apple-macosx14.4` and no `hdiutil`, `pkgbuild`, `notarytool` or `xcodebuild`; its security gate rejects package manifests. | Not applicable: `.github/workflows/build.yml` defines no other target. | Not applicable: `.github/workflows/release.yml` uploads only `MoveBreak.app.zip` and has no other packaging or notarization step. |

**Candidate gaps.** All three are confirmed:

- Archive: [#201](https://github.com/mkny13/movebreak/issues/201).
- Version stamp: [#202](https://github.com/mkny13/movebreak/issues/202).
- Login item: [#203](https://github.com/mkny13/movebreak/issues/203). A manual run with a temporary
  `HOME` and a stub `launchctl` also showed that a checkout path containing `&` produces a plist
  that fails `plutil -lint` while the installer exits 0.

The other `uncovered` cells need no separate issue. Certificate signing (row 3) depends on secrets
that are deliberately absent from `verify` and PR CI. A failed `codesign --sign` already stops the
release script, and #201's proposed shared packaging script would add `codesign --verify --strict`
to the release too. Launching the menu-bar UI from the bundle (row 2) needs a desktop session; #201
covers the headless signature and `--help` checks.

**PR CI trigger facts.** `pull_request` in `.github/workflows/build.yml` has no path or branch
filter, and the `verify` job has no `if:`. Release steps and their pre-merge equivalents:

| Release step (`.github/workflows/release.yml`) | Pre-merge equivalent |
|---|---|
| Checkout | Yes: the same pinned `actions/checkout`. |
| Validate tag and stamp version | None (#202). |
| Select Xcode | Yes: the same `sudo xcode-select -s /Applications/Xcode.app`. |
| Check security surface | Yes: `scripts/build_app.sh` runs `./scripts/check_security_surface.sh --self-test`. |
| Import signing identity | None, by design. |
| `./scripts/build_app.sh "MoveBreak Signing"` | Partial: the same script with an ad-hoc identity. |
| `ditto` archive | None (#201). |
| Create release | None, by design. |

**First built or exercised only at release:** items 3 (certificate-signed app), 4 (stamped
`Info.plist`), 5 (archive) and 6 (publication). Item 7 is not exercised by any gate or by the
release. Items 1 and 2 are built before merge; item 8 is not applicable.

**Owner decisions.** No operator `verify` change is proposed without knowing its effective command:
all three gaps can be closed inside `scripts/build_app.sh`, which the repository contract and PR CI
already run.

**Audit host note.** On the audit Mac, plain `./scripts/build_app.sh` failed in `swiftc`
(`SwiftUIMacros` plugin not found): `swiftc` came from Xcode 27.3 while
`xcrun --show-sdk-path` returned the CommandLineTools SDK. It passed with
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` and
`SDKROOT=$(xcrun --sdk macosx --show-sdk-path)`. `DEVELOPER_DIR=/Library/Developer/CommandLineTools`
alone failed with the same plugin error. This is a host toolchain matter, not an artifact coverage
gap.

## Module inventory

<!-- architecture-module-inventory:start -->

Each tracked Swift source appears exactly once below.

### Startup and orchestration

| Module | Responsibility |
|---|---|
| [`main.swift`](Sources/MoveBreak/main.swift) | Validates arguments, routes CLI modes and remote commands, then starts the accessory AppKit app. |
| [`AppDelegate.swift`](Sources/MoveBreak/AppDelegate.swift) | Composition root for serialized polling, menu/status UI, panel/logger callbacks, remote control, and updater idle gating. |
| [`RemoteControl.swift`](Sources/MoveBreak/RemoteControl.swift) | Same-user distributed-notification commands for show, pause/resume, and quit. |
| [`MainThread.swift`](Sources/MoveBreak/MainThread.swift) | Main-queue handoff helper for AppKit-bound callbacks. |

### Detection and diagnostics

| Module | Responsibility |
|---|---|
| [`AudioActivityMonitor.swift`](Sources/MoveBreak/AudioActivityMonitor.swift) | Reads CoreAudio process objects and live input/output flags. |
| [`RunningAppLookup.swift`](Sources/MoveBreak/RunningAppLookup.swift) | Caches PID-to-bundle-ID fallback lookup through `NSWorkspace`. |
| [`BundleIdentity.swift`](Sources/MoveBreak/BundleIdentity.swift) | Resolves known helper bundle IDs and prefixes to owning applications. |
| [`BrowserTabInspector.swift`](Sources/MoveBreak/BrowserTabInspector.swift) | Queries supported browsers, caches results, and classifies call/video/music URLs. |
| [`SessionDetector.swift`](Sources/MoveBreak/SessionDetector.swift) | Applies three-stage classification plus debounce, cooldown, and session lifecycle policy. |
| [`Diagnose.swift`](Sources/MoveBreak/Diagnose.swift) | Runs the live audio/tab/classification diagnostic table. |
| [`TabProbe.swift`](Sources/MoveBreak/TabProbe.swift) | Runs one-shot inspection of supported running browsers. |
| [`URLDisplay.swift`](Sources/MoveBreak/URLDisplay.swift) | Sanitizes diagnostic URLs to host-only display strings by default (full URL only with `verbose`). |
| [`Preferences.swift`](Sources/MoveBreak/Preferences.swift) | Owns validated detection/timing overrides plus non-secret Groundwork preferences. |

### Routine domain and UI

| Module | Responsibility |
|---|---|
| [`ExerciseCatalog.swift`](Sources/MoveBreak/ExerciseCatalog.swift) | Defines exercise, posture, and treadmill models and the bundled static catalog. |
| [`Routines.swift`](Sources/MoveBreak/Routines.swift) | Defines resolved routines, session shuffling, and the user-facing disclaimer. |
| [`RoutineCompletion.swift`](Sources/MoveBreak/RoutineCompletion.swift) | Builds idempotent structured per-run completions with explicit actual dose and warning reasons. |
| [`RoutineStore.swift`](Sources/MoveBreak/RoutineStore.swift) | Persists editable saved routines, seeds defaults, and resolves catalog IDs. |
| [`FloatingPanel.swift`](Sources/MoveBreak/FloatingPanel.swift) | Defines the non-activating AppKit host panel and full-screen placement behavior. |
| [`PromptPanel.swift`](Sources/MoveBreak/PromptPanel.swift) | Presents loading/error/offline/empty states, numbered choices, and generation-safe dismissal. |
| [`RoutineWindow.swift`](Sources/MoveBreak/RoutineWindow.swift) | Presents ordered clinical context, warning reasons, and actual-dose capture in the checklist; holds new prompts while it is open. |
| [`RoutineBuilderWindow.swift`](Sources/MoveBreak/RoutineBuilderWindow.swift) | Presents local routine create/rename/delete and catalog selection UI. |

### Completion persistence and Groundwork

| Module | Responsibility |
|---|---|
| [`SessionRecord.swift`](Sources/MoveBreak/SessionRecord.swift) | Backward-compatible local summary plus optional structured completion and destination. |
| [`PrivateFileStore.swift`](Sources/MoveBreak/PrivateFileStore.swift) | Descriptor-relative owner-only file reads, durable appends, and atomic replacements. |
| [`SessionLogger.swift`](Sources/MoveBreak/SessionLogger.swift) | Serial durable JSONL writes and launch reconciliation into the outbox. |
| [`GroundworkOutbox.swift`](Sources/MoveBreak/GroundworkOutbox.swift) | Owns atomic origin-bound queue state, receipts, failure classification, backoff, and retry status. |
| [`Keychain.swift`](Sources/MoveBreak/Keychain.swift) | Wraps device-local Keychain storage behind typed errors and a testable backend. |
| [`SecretInput.swift`](Sources/MoveBreak/SecretInput.swift) | Reads terminal secrets with echo disabled and signal-safe restoration. |

### Groundwork transport infrastructure

| Module | Responsibility |
|---|---|
| [`GroundworkModels.swift`](Sources/MoveBreak/GroundworkModels.swift) | Defines and validates versioned routine, dose, warning, provenance, completion, and receipt wire models. |
| [`GroundworkClient.swift`](Sources/MoveBreak/GroundworkClient.swift) | Builds authenticated GET/POST requests, maps typed failures, supports cancellation, and enforces redirect-origin policy. |
| [`GroundworkRoutineCache.swift`](Sources/MoveBreak/GroundworkRoutineCache.swift) | Atomically stores validated nonempty routines and resolves explicit live, empty, offline, corrupt, and fallback states. |
| [`GroundworkRoutineProvider.swift`](Sources/MoveBreak/GroundworkRoutineProvider.swift) | Fetches on prompt/manual invocation and maps cancellable live/cache/local availability into HUD offers. |
| [`GroundworkSetup.swift`](Sources/MoveBreak/GroundworkSetup.swift) | Validates interactive Groundwork configuration and stores origin-bound credentials. |

### Updates and process execution

| Module | Responsibility |
|---|---|
| [`Updater.swift`](Sources/MoveBreak/Updater.swift) | Checks releases, owns race-free download completion and timeout cleanup, stages verified bundles, swaps when idle, and relaunches. |
| [`UpdateValidation.swift`](Sources/MoveBreak/UpdateValidation.swift) | Validates releases, URLs, digests, bundle metadata, and semantic versions. |
| [`UpdateSecurity.swift`](Sources/MoveBreak/UpdateSecurity.swift) | Enforces staging containment, code-signature validity, and signer continuity. |
| [`ProcessRunner.swift`](Sources/MoveBreak/ProcessRunner.swift) | Executes fixed subprocesses without a shell, with output capture and timeouts. |

### Self-tests

| Module | Responsibility |
|---|---|
| [`SelfTest.swift`](Sources/MoveBreak/SelfTest.swift) | Declares and runs the complete CLI self-test suite manifest, timing each suite and the complete run. |
| [`SelfTestSupport.swift`](Sources/MoveBreak/SelfTestSupport.swift) | Supplies reporters, case counting, assertions, temporary directories, cleanup checks, and standard-stream capture whose pipe endpoints and saved descriptors each have one lexical owner, with injectable POSIX seams for failure tests. |
| [`DetectionSelfTests.swift`](Sources/MoveBreak/DetectionSelfTests.swift) | Tests identity resolution, tab rules, lifecycle policy, scheduling, and settings validation. |
| [`PersistenceSelfTests.swift`](Sources/MoveBreak/PersistenceSelfTests.swift) | Tests record compatibility, persistence boundaries, recovery, retries, origin binding, and legacy isolation. |
| [`SecuritySelfTests.swift`](Sources/MoveBreak/SecuritySelfTests.swift) | Tests secret input, Keychain behavior, credential boundaries, and URL redaction. |
| [`UpdateSelfTests.swift`](Sources/MoveBreak/UpdateSelfTests.swift) | Tests download completion races plus release, archive, bundle, staging, signer, and subprocess update boundaries. |
| [`GroundworkSelfTests.swift`](Sources/MoveBreak/GroundworkSelfTests.swift) | Tests the offline wire contract, request/failure boundary, redirect policy, cache provenance, and setup isolation. |

<!-- architecture-module-inventory:end -->
