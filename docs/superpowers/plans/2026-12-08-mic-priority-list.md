# Microphone Priority List Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task.

**Goal:** `microphone` in config.json becomes an ordered list of device UIDs; Ara records from the first connected one. Spec: `docs/superpowers/specs/2026-12-08-mic-priority-list-design.md` (read it first; its "What will be true" list and "Tests" section are the acceptance criteria).

**Tech:** Swift 6, SwiftPM, swift-testing. Build `swift build`; tests `swift test` (about 800 tests; all must pass). The Metal toolchain is installed; if a build says otherwise, run `xcodebuild -downloadComponent MetalToolchain`.

## Global constraints

- Branch `main` in `~/src/dev/ara-parrot`. Commit each task. No Claude attribution in commit messages. Do not push.
- The upstream-PR branch is cut later from `origin/master`; keep every commit in this plan free of unrelated changes so they cherry-pick cleanly. The spec and this plan are in their own commit, which will not be cherry-picked.
- Keep the existing guarantees: config decode of `microphone` never throws (warn, behave as unset, keep siblings); persistence goes through `rewriteOneKey`, which preserves unknown keys and leaves an unparseable file byte-for-byte untouched; `MicrophoneStore.onChange` fires only on an actual change and outside the lock.
- Do not remove existing comments unless they become false; update the ones this change makes false (the "no filtering cleverness" comment on `CoreAudioInputs.devices`, `Config.microphone`'s doc comment, the menu model's "check marks the pick" comment).
- Test names in the spec are function names; give each a `@Test("…")` description in the file's existing style.

## Task 1: Acceptance tests (own commit, before the code)

Files: `Tests/AraCoreTests/ConfigTests.swift`, `Tests/AraCoreTests/MicrophoneStoreTests.swift`, `Tests/AraCoreTests/MenuMicrophoneTests.swift`, plus minimal stubs in `Sources/AraCore/Config/Config.swift`, `Sources/AraCore/Audio/MicrophoneStore.swift`, `Sources/AraCore/UI/MicrophoneMenuModel.swift`.

1. Write every test the spec lists, against this API:
   - `Config.microphones: [String]` (decoded from JSON key `microphone`).
   - `Config.persistMicrophones(_ uids: [String], at url: URL? = nil) throws`.
   - `MicrophoneStore.resolve(preferredUIDs: [String], devices:, systemDefaultID:) -> Effective`.
   - `MicrophoneStore.init(preferredUIDs: [String], …)` for both the public and the seam initializer; `preferredUIDs: [String]` read accessor; `@discardableResult func pick(_ uid: String?) -> [String]` (nil clears; returns the new list for the caller to persist; read-modify-write under the store's lock; re-resolves and fires `onChange` like `setPreferredUID` does today).
   - `MicrophoneMenuModel.compute(devices:, preferredUIDs:, effective:)`.
   - `CoreAudioInputs.isListed(uid: String) -> Bool` (pure; false for the `CADefaultDeviceAggregate` prefix). `devices()` filters with it.
2. Rewrite the existing tests that use the single-UID API to the list API without changing what they assert, except the one the spec reverses ("an array-typed microphone behaves as unset, siblings intact" becomes `microphoneListLoadsInOrder`). List every existing test you changed, and why, in the commit message.
3. Add stubs so the target compiles: the new signatures, delegating to today's single-UID behaviour (use the first list element) or returning a wrong-but-typed value. No real logic. Keep the old single-UID APIs in place; callers (`Sources/ara/Ara.swift`, `AudioCaptureHardwareTests`) migrate in Task 3.
4. Run `swift test`. Each new behaviour test must fail on its assertions, for the reason its name gives, not in setup or compilation. Tests a delegating stub already satisfies (`singleStringMicrophoneStillLoads`, `emptyListFollowsSystemDefault`) are regression guards; list them as such. Migrated tests whose expected value changes on purpose (JSON shape after a save, the fallback status text) count as new behaviour tests. Record which fail and why. Unchanged existing tests must still pass.
5. Commit: "Add acceptance tests for the microphone priority list".

Extra tests the plan review added (write them in Task 1 too):

- `unpluggingTopMicFallsToSecondListed` (store): list [A, B], both connected, A unplugged → `.chosen(B)`, `onChange` fired once. Without it, a two-mic list only ever proves "first" or "fallback".
- `pickingSystemDefaultWithNoInputsStillFiresOnChange` (store): zero devices, list [A], `pick(nil)` → `onChange` fires. Otherwise the menu keeps a stale checkmark, because `effective` stays `.none` and the change predicate ignores the list.
- `persistingOneMicrophoneWritesAnArray` (config).
- `aggregateDevicesAreHidden` asserts `isListed` false for `CADefaultDeviceAggregate-1234-5` and true for a user aggregate UID such as `~:AMS2_Aggregate:0` and for ordinary UIDs.

## Task 2: Config

`CodingKeys` maps the `microphones` property to the JSON key `"microphone"`. `Config.microphones` decode: string → `[s]`; array of strings → in order, empty strings dropped, duplicates keep first position; null or absent → `[]`; anything else → `[]` plus exactly one warning through the existing `microphoneProblem` path, siblings kept. Loading never writes the file. `persistMicrophones`: empty list removes the key, otherwise writes a JSON array via `rewriteOneKey`. Remove `persistMicrophone` once nothing calls it. Config tests pass. Commit.

## Task 3: Store, enumeration, menu model

- `resolve`: first UID in list order whose device is connected → `.chosen`; otherwise system default, else first input → `.systemDefault` when the list is empty, `.fallback` when not; no devices → `.none`.
- `pick`: nil clears; otherwise remove the UID if present and insert at index 0. Then the same refresh path as today, except that a change to the list itself also counts as a change for `onChange` (the menu checkmark depends on the list, not only on `effective`).
- Routing: the capture keeps recording from the device it started on; a newly preferred device is used from the next utterance (`deviceProvider` is read at `start()`). Unchanged from today; do not add mid-utterance switching.
- `CoreAudioInputs.devices()` skips UIDs for which `isListed` is false.
- Menu model: "System default" checked iff the list is empty; a device row checked iff `effective == .chosen(thatDevice)`; fallback status `no preferred mic connected — using <name>`; `.none` status unchanged.
- Migrate the callers in this task: `Sources/ara/Ara.swift` (`MicrophoneStore(preferredUIDs: config.microphones)`; the menu refresh passes `preferredUIDs`; `onMicrophonePicked` does `let list = micStore.pick(uid)` then `Config.persistMicrophones(list)`, keeping the existing best-effort stderr warning) and `AudioCaptureHardwareTests`. Then remove `setPreferredUID`, `preferredUID`, `persistMicrophone`, and the scalar `microphone` property. Grep `Sources` and `Tests` for any other reader.
- `swift build` and all store, menu and config tests pass. Commit.

## Task 4: Docs

- README: the `## Microphone` section, the feature summary that describes pinning one mic (around line 358), the menu table's fallback status text (around 387), and the config table's `microphone` row (around 477). The `## Microphone` section: describe the list (string or array, first connected wins, menu pick moves to front, System default clears, example JSON with two UIDs). `docs/architecture.md`: update every mention of the single microphone UID. Hidden aggregate device: one sentence in README.
- `swift build -c release` and the full `swift test` pass. Commit.

## Task 5: Final review

Whole-branch review of the diff since the spec commit against the spec's "What will be true" list. Report whether any test from Task 1 changed after its commit, and why.
