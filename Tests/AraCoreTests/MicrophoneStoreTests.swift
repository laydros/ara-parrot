import CoreAudio
import Foundation
import Testing
@testable import AraCore

@Suite("MicrophoneStore")
struct MicrophoneStoreTests {
    private static func dev(
        _ id: AudioDeviceID, _ uid: String, _ name: String
    ) -> MicrophoneStore.Device {
        MicrophoneStore.Device(id: id, uid: uid, name: name)
    }

    private static let yeti = dev(41, "uid-yeti", "Yeti")
    private static let builtIn = dev(52, "uid-built-in", "MacBook Pro Microphone")
    private static let airpods = dev(63, "uid-airpods", "AirPods Pro")

    // MARK: - resolve, the pure rule

    @Test("a connected preferred device is chosen")
    func preferredConnected() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti"],
            devices: [Self.builtIn, Self.yeti],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .chosen(Self.yeti))
    }

    @Test("the preference beats the system default when both are connected")
    func preferredBeatsDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-airpods"],
            devices: [Self.builtIn, Self.airpods],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .chosen(Self.airpods))
    }

    @Test("a disconnected preference falls back to the system default, and says so")
    func preferredMissingFallsBackToDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti"],
            devices: [Self.builtIn, Self.airpods],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .fallback(Self.builtIn))
    }

    @Test("a disconnected preference with no system default falls back to the first input")
    func preferredMissingNoDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti"],
            devices: [Self.airpods, Self.builtIn],
            systemDefaultID: nil)
        #expect(effective == .fallback(Self.airpods))
    }

    @Test("a system default that is not an input device is skipped for the first input")
    func defaultNotInList() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti"],
            devices: [Self.airpods],
            systemDefaultID: 999)
        #expect(effective == .fallback(Self.airpods))
    }

    @Test("a disconnected preference with no devices at all resolves to none")
    func preferredMissingEmptyList() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti"], devices: [], systemDefaultID: nil)
        #expect(effective == .none)
    }

    @Test("an empty list uses the system default")
    func emptyListFollowsSystemDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: [],
            devices: [Self.yeti, Self.builtIn],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .systemDefault(Self.builtIn))
    }

    @Test("no preference and no default uses the first input")
    func noPreferenceNoDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: [],
            devices: [Self.yeti, Self.builtIn],
            systemDefaultID: nil)
        #expect(effective == .systemDefault(Self.yeti))
    }

    @Test("no preference and no devices resolves to none")
    func noPreferenceEmptyList() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: [], devices: [], systemDefaultID: nil)
        #expect(effective == .none)
    }

    // MARK: - resolve, a priority list

    @Test("with several listed mics connected, the highest-priority one records")
    func firstConnectedListedMicWins() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti", "uid-airpods"],
            devices: [Self.builtIn, Self.airpods, Self.yeti],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .chosen(Self.yeti))
    }

    /// At work the home mic is absent; the headset listed second must win
    /// over the system default.
    @Test("an unplugged higher-priority mic is skipped for the next listed one")
    func skipsUnpluggedHigherPriorityMic() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti", "uid-airpods"],
            devices: [Self.builtIn, Self.airpods],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .chosen(Self.airpods))
    }

    @Test("no listed mic connected falls back to the system default, and says so")
    func noListedMicConnectedFallsBackToDefault() {
        let effective = MicrophoneStore.resolve(
            preferredUIDs: ["uid-yeti", "uid-airpods"],
            devices: [Self.builtIn],
            systemDefaultID: Self.builtIn.id)
        #expect(effective == .fallback(Self.builtIn))
    }

    // MARK: - the store around it

    /// Stands in for Core Audio: the test mutates `devices`/`defaultID` and
    /// then fires the captured listener, exactly what a real device unplug
    /// does.
    private final class FakeHardware {
        var devices: [MicrophoneStore.Device] = []
        var defaultID: AudioDeviceID?
        var fire: (() -> Void)?
        var listenerRemoved = false

        func store(preferredUIDs: [String] = []) -> MicrophoneStore {
            MicrophoneStore(
                preferredUIDs: preferredUIDs,
                enumerate: { self.devices },
                defaultInputID: { self.defaultID },
                startListening: { refresh in
                    self.fire = refresh
                    return { self.listenerRemoved = true }
                })
        }
    }

    @Test("initial state reflects the hardware at init")
    func initialState() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        #expect(store.devices == [Self.builtIn, Self.yeti])
        #expect(store.effective == .systemDefault(Self.builtIn))
    }

    @Test("a device-list change updates the list and fires onChange once")
    func listChangeFiresOnce() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        var changes = 0
        store.onChange = { changes += 1 }

        hw.devices = [Self.builtIn, Self.yeti]
        hw.fire?()
        #expect(store.devices == [Self.builtIn, Self.yeti])
        #expect(changes == 1)
    }

    @Test("an event that changes nothing does not fire onChange")
    func noOpEventIsSilent() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        var changes = 0
        store.onChange = { changes += 1 }

        hw.fire?()
        #expect(changes == 0)
    }

    @Test("a default-input change re-resolves and fires")
    func defaultChangeFires() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        var changes = 0
        store.onChange = { changes += 1 }

        hw.defaultID = Self.yeti.id
        hw.fire?()
        #expect(store.effective == .systemDefault(Self.yeti))
        #expect(changes == 1)
    }

    @Test("unplugging the preferred device degrades to fallback and fires")
    func unplugPreferredDegrades() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti"])
        #expect(store.effective == .chosen(Self.yeti))
        var changes = 0
        store.onChange = { changes += 1 }

        hw.devices = [Self.builtIn]
        hw.fire?()
        #expect(store.effective == .fallback(Self.builtIn))
        #expect(changes == 1)

        // Replug: the preference is remembered, not forgotten on fallback.
        hw.devices = [Self.builtIn, Self.yeti]
        hw.fire?()
        #expect(store.effective == .chosen(Self.yeti))
        #expect(changes == 2)
    }

    @Test("pick re-resolves and fires")
    func pickFires() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        var changes = 0
        store.onChange = { changes += 1 }

        store.pick("uid-yeti")
        #expect(store.effective == .chosen(Self.yeti))
        #expect(changes == 1)

        store.pick(nil)
        #expect(store.effective == .systemDefault(Self.builtIn))
        #expect(changes == 2)
    }

    @Test("a pick that changes nothing stays silent")
    func pickNoChangeSilent() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        hw.defaultID = Self.builtIn.id
        let store = hw.store()
        var changes = 0
        store.onChange = { changes += 1 }

        store.pick(nil)
        #expect(changes == 0)
    }

    /// The top entry stays unplugged throughout, so the switch is between two
    /// lower-ranked entries: the second, plugged in, beats the third.
    @Test("plugging in a higher-priority mic switches to it and fires")
    func pluggingInHigherPriorityMicSwitchesToIt() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti", "uid-airpods", "uid-built-in"])
        #expect(store.effective == .chosen(Self.builtIn))
        var changes = 0
        store.onChange = { changes += 1 }

        hw.devices = [Self.builtIn, Self.airpods]
        hw.fire?()
        #expect(store.effective == .chosen(Self.airpods))
        #expect(changes == 1)
    }

    @Test("unplugging the top listed mic falls to the second listed one and fires once")
    func unpluggingTopMicFallsToSecondListed() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti", "uid-airpods"])
        #expect(store.effective == .chosen(Self.yeti))
        var changes = 0
        store.onChange = { changes += 1 }

        hw.devices = [Self.builtIn, Self.airpods]
        hw.fire?()
        #expect(store.effective == .chosen(Self.airpods))
        #expect(changes == 1)
    }

    @Test("picking a listed mic moves it to the top, without a duplicate")
    func pickMovesMicToTopWithoutDuplicates() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti", "uid-airpods", "uid-built-in"])

        let saved = store.pick("uid-airpods")
        #expect(saved == ["uid-airpods", "uid-yeti", "uid-built-in"])
        #expect(store.preferredUIDs == saved)
        #expect(store.effective == .chosen(Self.airpods))
    }

    @Test("picking an unlisted mic inserts it at the top")
    func pickInsertsUnlistedMicAtTop() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti"])

        let saved = store.pick("uid-airpods")
        #expect(saved == ["uid-airpods", "uid-yeti"])
        #expect(store.preferredUIDs == saved)
        #expect(store.effective == .chosen(Self.airpods))
    }

    @Test("picking System default clears the list")
    func pickingSystemDefaultClearsList() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti", "uid-airpods"])

        let saved = store.pick(nil)
        #expect(saved == [])
        #expect(store.preferredUIDs == [])
        #expect(store.effective == .systemDefault(Self.builtIn))
    }

    /// The user edits config.json while Ara runs, then picks from the menu.
    /// The pick must apply to the edited list, or saving it deletes the
    /// entries they added and undoes the order they set.
    @Test("a pick onto the list on disk keeps entries hand-added since startup")
    func pickKeepsEntriesHandAddedSinceStartup() {
        let home = Self.dev(70, "home", "Home USB Mic")
        let work = Self.dev(71, "work", "Work Headset")
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, home, work]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["home", "work"])
        var changes = 0
        store.onChange = { changes += 1 }

        let saved = store.pick("home", onto: ["work", "home", "dock"])
        #expect(saved == ["home", "work", "dock"])
        #expect(store.preferredUIDs == saved)
        #expect(store.effective == .chosen(home))
        #expect(changes == 1)
    }

    /// The list on disk can name Core Audio's per-process aggregate (older
    /// menus listed it); adopting it must drop that entry exactly as startup
    /// does, or the pick writes it back to disk.
    @Test("a pick onto the list on disk drops hidden aggregates from it")
    func pickOntoDropsHiddenAggregates() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id
        let store = hw.store(preferredUIDs: ["uid-yeti"])

        let saved = store.pick(
            "uid-airpods",
            onto: ["CADefaultDeviceAggregate-1234-5", "uid-yeti", "uid-built-in"])
        #expect(saved == ["uid-airpods", "uid-yeti", "uid-built-in"])
        #expect(store.preferredUIDs == saved)
    }

    /// With no inputs, `effective` is `.none` before and after, yet the list
    /// changed: without the notification the menu keeps a stale checkmark.
    @Test("picking System default with no inputs still fires onChange")
    func pickingSystemDefaultWithNoInputsStillFiresOnChange() {
        let hw = FakeHardware()
        let store = hw.store(preferredUIDs: ["uid-yeti"])
        #expect(store.effective == .none)
        var changes = 0
        store.onChange = { changes += 1 }

        store.pick(nil)
        #expect(changes == 1)
    }

    @Test("deinit removes the listeners")
    func deinitRemovesListeners() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        var store: MicrophoneStore? = hw.store()
        _ = store?.devices
        store = nil
        #expect(hw.listenerRemoved)
    }

    @Test("preferredUIDs is readable — the menu needs it to place the check")
    func preferredUIDsReadable() {
        let hw = FakeHardware()
        hw.devices = [Self.builtIn]
        let store = hw.store(preferredUIDs: ["uid-yeti"])
        #expect(store.preferredUIDs == ["uid-yeti"])

        store.pick(nil)
        #expect(store.preferredUIDs == [])
    }

    @Test("Effective.device exposes the resolved device, or nil for none")
    func effectiveDeviceAccessor() {
        #expect(MicrophoneStore.Effective.chosen(Self.yeti).device == Self.yeti)
        #expect(MicrophoneStore.Effective.fallback(Self.builtIn).device == Self.builtIn)
        #expect(MicrophoneStore.Effective.systemDefault(Self.airpods).device == Self.airpods)
        #expect(MicrophoneStore.Effective.none.device == nil)
    }

    /// Older Ara menus listed Core Audio's per-process aggregate, so a saved
    /// config can name one. It must not count as a preference: otherwise
    /// "System default" loses its check, the menu warns about a fallback, and
    /// the next pick writes the hidden UID back to disk.
    @Test("a saved hidden-aggregate preference is ignored and never written back")
    func savedHiddenAggregatePreferenceIsIgnored() {
        let aggregate = "CADefaultDeviceAggregate-1234-5"
        let hw = FakeHardware()
        hw.devices = [Self.builtIn, Self.yeti, Self.airpods]
        hw.defaultID = Self.builtIn.id

        let onlyAggregate = hw.store(preferredUIDs: [aggregate])
        #expect(onlyAggregate.preferredUIDs == [])
        #expect(onlyAggregate.effective == .systemDefault(Self.builtIn))

        let mixed = hw.store(preferredUIDs: [aggregate, "uid-yeti"])
        #expect(mixed.pick("uid-airpods") == ["uid-airpods", "uid-yeti"])

        let listed = hw.store(preferredUIDs: ["uid-yeti"])
        #expect(listed.pick(aggregate) == ["uid-yeti"])
        #expect(listed.preferredUIDs == ["uid-yeti"])
    }

    /// Device state shared between the test thread and the threads running
    /// refreshes. `enumerate` can be armed to stop once, after it has read the
    /// device list, until the test releases it.
    private final class GatedHardware: @unchecked Sendable {
        private let lock = NSLock()
        private var _devices: [MicrophoneStore.Device] = []
        private var armed = false
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var fire: (() -> Void)?

        var devices: [MicrophoneStore.Device] {
            get { lock.lock(); defer { lock.unlock() }; return _devices }
            set { lock.lock(); defer { lock.unlock() }; _devices = newValue }
        }

        func armGate() { lock.lock(); armed = true; lock.unlock() }

        func enumerate() -> [MicrophoneStore.Device] {
            lock.lock()
            let snapshot = _devices
            let stop = armed
            armed = false
            lock.unlock()
            if stop {
                entered.signal()
                release.wait()
            }
            return snapshot
        }
    }

    /// How long the race test waits for a thread before calling it hung, so a
    /// deadlock fails the test instead of stalling the suite. Far above any
    /// real wait in it.
    private static let hangLimit: DispatchTimeInterval = .seconds(5)

    /// A pick samples the hardware while the mic is still plugged in, then
    /// stalls; the unplug event arrives meanwhile. Whatever the timing, the
    /// store must end on the newer sample, or the next utterance targets a
    /// device that is gone.
    @Test("a pick's older hardware sample never overwrites a newer unplug")
    func pickSampleNeverOverwritesNewerUnplug() throws {
        let hw = GatedHardware()
        hw.devices = [Self.builtIn, Self.yeti]
        let store = MicrophoneStore(
            preferredUIDs: [],
            enumerate: { hw.enumerate() },
            defaultInputID: { Self.builtIn.id },
            startListening: { refresh in
                hw.fire = refresh
                return {}
            })
        let fire = hw.fire!

        hw.armGate()
        let pickDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.pick("uid-yeti")
            pickDone.signal()
        }
        try #require(hw.entered.wait(timeout: .now() + Self.hangLimit) == .success)

        hw.devices = [Self.builtIn]
        let unplugDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            fire()
            unplugDone.signal()
        }
        // Give an unserialized unplug refresh time to publish ahead of the
        // stalled pick. A serialized one waits for the pick instead, which is
        // the behaviour under test; the timeout only bounds that wait.
        let unplugFinishedFirst =
            unplugDone.wait(timeout: .now() + .milliseconds(300)) == .success
        hw.release.signal()
        try #require(pickDone.wait(timeout: .now() + Self.hangLimit) == .success)
        if !unplugFinishedFirst {
            try #require(unplugDone.wait(timeout: .now() + Self.hangLimit) == .success)
        }

        #expect(store.devices == [Self.builtIn])
        #expect(store.effective == .fallback(Self.builtIn))
        #expect(store.preferredUIDs == ["uid-yeti"])
    }

    // MARK: - enumeration

    /// Core Audio's private per-process default-device aggregate is hidden;
    /// an aggregate the user built in Audio MIDI Setup is not.
    @Test("Core Audio's per-process default aggregate is hidden; user aggregates are not")
    func aggregateDevicesAreHidden() {
        #expect(!CoreAudioInputs.isListed(uid: "CADefaultDeviceAggregate-1234-5"))
        // The rule is the prefix, not the `-<pid>-<n>` shape after it.
        #expect(!CoreAudioInputs.isListed(uid: "CADefaultDeviceAggregate"))
        #expect(!CoreAudioInputs.isListed(uid: "CADefaultDeviceAggregate:7"))
        #expect(CoreAudioInputs.isListed(uid: "~:AMS2_Aggregate:0"))
        #expect(CoreAudioInputs.isListed(uid: "BuiltInMicrophoneDevice"))
        #expect(CoreAudioInputs.isListed(uid: "AppleUSBAudioEngine:Blue:Yeti:123:1"))
    }
}
