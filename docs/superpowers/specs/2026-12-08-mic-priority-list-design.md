# Microphone priority list

Date: 2026-12-08. Status: approved.

## Problem

`microphone` in `~/.config/ara/config.json` holds one device UID. When that device is unplugged, Ara falls back to the system default input. A laptop used in two places with a different mic in each (a USB mic at home, a USB headset at work) can only prefer one; in the other place, Ara records from the system default, which in clamshell mode is the built-in mic behind a closed lid.

The mic menu also lists `CADefaultDeviceAggregate-<pid>-<n>`, a private aggregate device Core Audio creates for a process's default-device I/O. It is not a microphone anyone means to pick.

## What will be true when done

1. `microphone` accepts either one UID string (every existing config keeps working, unchanged on disk) or an array of UID strings in priority order.
2. Ara records from the first UID in the list whose device is connected. When none is connected, it records from the system default input (or the first input when there is no default) and the menu status line reads `no preferred mic connected — using <name>`.
3. Plugging in a higher-priority device re-resolves to it, through the same device-change path that exists today. Unplugging it falls to the next connected one.
4. Picking a device in the Microphone menu moves its UID to the front of the list, or inserts it at the front if absent. No duplicates. Picking "System default" clears the list.
5. The menu saves the list as a JSON array, every other key in the file untouched (the existing `rewriteOneKey` guarantee). An empty list removes the key.
6. The menu checkmark sits on the device actually recording when it was chosen from the list; on "System default" when the list is empty; on nothing when the list is non-empty but no listed device is connected.
7. Devices whose UID starts with `CADefaultDeviceAggregate` are not listed, cannot be preferred, and are never resolved to.

## Decisions

- **Key name stays `microphone`.** Renaming it would orphan every existing config. The Swift property becomes `microphones: [String]` (empty means no preference), since it is a list now.
- **Malformed value keeps the existing guarantee.** A number, an object, or an array containing a non-string warns once on stderr and behaves as unset; sibling keys survive. Empty-string entries are dropped. Duplicate entries keep their first position. This reverses the existing test "an array-typed microphone behaves as unset, siblings intact"; that test changes on purpose, to "an array of strings is a priority list".
- **The menu always writes an array**, even with one entry. An older Ara reading an array treats it as malformed: one warning, system default, no lost keys. Writing a bare string for one entry would buy compatibility only for downgrades, at the cost of two write shapes.
- **"System default" clears the list.** It means "no preference". Accepted cost: one click discards a hand-written order. The order can be retyped in config.json.
- **The aggregate filter is a UID prefix, not a type check.** The existing comment says aggregates appear "as themselves, no filtering cleverness", and user-made aggregates (Audio MIDI Setup) still do. Only Core Audio's private per-process default-device aggregate is hidden; it is created and destroyed with a process and no config could usefully name it.

## Tests

Each named for what breaks when it fails.

Config (`ConfigTests`):

- `singleStringMicrophoneStillLoads`: existing configs lose their mic.
- `microphoneListLoadsInOrder`: the priority order is scrambled.
- `microphoneListDropsEmptyAndDuplicateEntries`: a duplicate or blank entry is tried as a device.
- `malformedMicrophoneListWarnsAndUsesDefault`: a typo throws away the whole config file (array with a number; a number; an object).
- `persistMicrophonesWritesArrayAndKeepsOtherKeys`: a menu click deletes settings, including unknown keys.
- `persistingEmptyMicrophoneListRemovesKey`: "System default" leaves a stale list behind.

Resolution and store (`MicrophoneStoreTests`):

- `firstConnectedListedMicWins`: with both connected, the second-priority mic records.
- `skipsUnpluggedHigherPriorityMic`: at work, Ara uses the built-in mic instead of the headset.
- `noListedMicConnectedFallsBackToDefault`: resolves to `.fallback`, not `.chosen` or `.none`.
- `emptyListFollowsSystemDefault`: resolves to `.systemDefault`.
- `pluggingInHigherPriorityMicSwitchesToIt`: a device-list event re-resolves and fires `onChange`.
- `pickMovesMicToTopWithoutDuplicates`: the list grows a duplicate or keeps the old order.
- `pickInsertsUnlistedMicAtTop`
- `pickingSystemDefaultClearsList`

Menu (`MenuMicrophoneTests`):

- `menuChecksTheListedMicInUse`: the check sits on a listed-but-not-recording device.
- `noListedMicConnectedChecksNothingAndSaysSo`: the status line is missing or wrong.
- `emptyListChecksSystemDefault`

Enumeration (`MicrophoneStoreTests`):

- `aggregateDevicesAreHidden`: the `CADefaultDeviceAggregate-*` UID is listed; a user-named aggregate UID is still listed.

## Out of scope

- A menu editor for the list (reorder, remove one entry).
- Per-location profiles.
