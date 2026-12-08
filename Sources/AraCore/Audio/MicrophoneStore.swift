import CoreAudio
import Foundation

/// Tracks the connected audio *input* devices and resolves which one ara
/// should record from, given a priority list of preferred device UIDs.
///
/// The store never touches the system default input — routing is per-engine,
/// applied by `AudioCapture` via the input unit's current-device property. It
/// is event-driven: Core Audio property listeners for the device list and the
/// default input feed one `refresh` path, and `onChange` fires only when the
/// device list, the preference list, or the resolved result actually changed,
/// so a burst of hardware notifications (a USB hub replug fires several)
/// collapses into the changes that matter.
///
/// All Core Audio access lives behind three injected function values —
/// `enumerate`, `defaultInputID`, `startListening` — so every rule in here is
/// exercised by tests on machines whose microphones are not unpluggable on
/// demand. The public initializer wires the real hardware.
public final class MicrophoneStore {
    /// One connected input device. `uid` is the identifier that survives
    /// replug and reboot and is what `Config.microphones` stores; `id` is the
    /// transient handle `AudioCapture` routes with; `name` is for the menu.
    public struct Device: Equatable, Sendable {
        public let id: AudioDeviceID
        public let uid: String
        public let name: String

        public init(id: AudioDeviceID, uid: String, name: String) {
            self.id = id
            self.uid = uid
            self.name = name
        }
    }

    /// The resolved device together with *why* it was resolved, so the menu
    /// can label the state honestly rather than showing a checkmark on a
    /// device that is not actually in use.
    public enum Effective: Equatable, Sendable {
        /// The highest-priority listed device that is connected.
        case chosen(Device)
        /// The user listed devices but none is connected; this device is
        /// standing in until one returns.
        case fallback(Device)
        /// No preference; following the system default (or, when the default
        /// is not an input, the first available input).
        case systemDefault(Device)
        /// No input devices exist at all.
        case none

        public var device: Device? {
            switch self {
            case .chosen(let d), .fallback(let d), .systemDefault(let d): return d
            case .none: return nil
            }
        }
    }

    // MARK: - State

    private let lock = NSLock()
    /// Held for a whole refresh, hardware reads included, so refreshes
    /// publish in the order they sampled the hardware. Separate from `lock`
    /// so reads of `devices`/`effective` never wait on Core Audio.
    private let refreshLock = NSLock()
    private var _devices: [Device]
    private var _effective: Effective
    private var _preferredUIDs: [String]
    private var _onChange: (() -> Void)?

    private let enumerate: () -> [Device]
    private let defaultInputID: () -> AudioDeviceID?
    private var stopListening: (() -> Void)?

    /// The connected input devices, most recently observed.
    public var devices: [Device] {
        lock.lock()
        defer { lock.unlock() }
        return _devices
    }

    /// The device ara should record from right now, and why.
    public var effective: Effective {
        lock.lock()
        defer { lock.unlock() }
        return _effective
    }

    /// The user's preferred devices in priority order, empty for "follow the
    /// system default". Distinct from `effective`: with no input connected,
    /// an empty and a non-empty list both resolve to `.none`, and the menu's
    /// "System default" check depends on which it is.
    public var preferredUIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _preferredUIDs
    }

    /// Fired after the device list, the preference list, or the resolved
    /// device changed — never for an event that changed none of them. Invoked
    /// on an arbitrary queue (the listener's queue for hardware events, the
    /// caller's thread for `pick`); hop to main before touching UI.
    public var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onChange }
        set { lock.lock(); defer { lock.unlock() }; _onChange = newValue }
    }

    // MARK: - Lifecycle

    /// Watches the real hardware. `preferredUIDs` is `Config.microphones`.
    public convenience init(preferredUIDs: [String] = []) {
        self.init(
            preferredUIDs: preferredUIDs,
            enumerate: CoreAudioInputs.devices,
            defaultInputID: CoreAudioInputs.defaultInputID,
            startListening: CoreAudioInputs.listen)
    }

    /// The seam. `startListening` receives the store's refresh and returns the
    /// matching removal, which `deinit` invokes — registration and removal are
    /// forced into pairs by the shape of the parameter.
    ///
    /// UIDs that `CoreAudioInputs.isListed` rejects are dropped: older
    /// versions listed Core Audio's per-process aggregate in the menu, so a
    /// saved config can name one, and keeping it would make a list that can
    /// never match look like a preference.
    init(preferredUIDs: [String],
         enumerate: @escaping () -> [Device],
         defaultInputID: @escaping () -> AudioDeviceID?,
         startListening: (@escaping () -> Void) -> (() -> Void)) {
        let preferredUIDs = preferredUIDs.filter { CoreAudioInputs.isListed(uid: $0) }
        self._preferredUIDs = preferredUIDs
        self.enumerate = enumerate
        self.defaultInputID = defaultInputID
        let list = enumerate()
        _devices = list
        _effective = Self.resolve(
            preferredUIDs: preferredUIDs, devices: list, systemDefaultID: defaultInputID())
        stopListening = startListening { [weak self] in self?.refresh() }
    }

    deinit {
        stopListening?()
    }

    // MARK: - Behaviour

    /// Applies a menu pick to the priority list (in memory — persisting it is
    /// the caller's job) and re-resolves immediately. A UID moves to the top,
    /// or is inserted there when absent, leaving no other copy of it; `nil`
    /// clears the list. A UID `CoreAudioInputs.isListed` rejects leaves the
    /// list as it is. Returns the list as it now stands, for the caller to
    /// persist.
    ///
    /// A non-nil `base` replaces the held list before the pick applies — the
    /// caller passes the list currently in config.json, so hand edits made
    /// since startup are kept. UIDs `isListed` rejects are dropped from it,
    /// as the initializer does. Adopting `base` and applying the pick are one
    /// step under the lock, so no hardware event resolves against the one
    /// without the other.
    @discardableResult
    public func pick(_ uid: String?, onto base: [String]? = nil) -> [String] {
        refresh { held in
            let list = base?.filter { CoreAudioInputs.isListed(uid: $0) } ?? held
            guard let uid else { return [] }
            guard CoreAudioInputs.isListed(uid: uid) else { return list }
            return [uid] + list.filter { $0 != uid }
        }
    }

    /// The pure resolution rule: the first listed UID that is connected →
    /// system default if it is an input → first available input → none. No
    /// Core Audio in sight, so every branch is unit-testable. A listed UID
    /// that is not enumerated (unplugged, or hidden by
    /// `CoreAudioInputs.isListed`) never matches.
    static func resolve(
        preferredUIDs: [String],
        devices: [Device],
        systemDefaultID: AudioDeviceID?
    ) -> Effective {
        for uid in preferredUIDs {
            if let match = devices.first(where: { $0.uid == uid }) {
                return .chosen(match)
            }
        }
        let candidate = devices.first(where: { $0.id == systemDefaultID }) ?? devices.first
        guard let candidate else { return .none }
        return preferredUIDs.isEmpty ? .systemDefault(candidate) : .fallback(candidate)
    }

    /// The single path every event funnels through: re-enumerate, optionally
    /// rewrite the preference list, re-resolve, and notify only on an actual
    /// change. The list rewrite happens inside the same locked section as the
    /// resolve and the comparison, so a concurrent hardware event can neither
    /// resolve against a half-applied pick nor swallow the pick's notification.
    /// `refreshLock` spans the hardware reads too, so a refresh that sampled
    /// the hardware earlier can never publish after one that sampled it later
    /// — otherwise a pick that read a mic just before it was unplugged could
    /// overwrite the unplug, and the next utterance would target a device
    /// that is gone. The callback runs outside both locks so an observer may
    /// read `devices`/`effective`/`preferredUIDs`, or call `pick`,
    /// re-entrantly. Returns the list the resolve used.
    @discardableResult
    private func refresh(updatingPreferences update: (([String]) -> [String])? = nil) -> [String] {
        refreshLock.lock()
        let list = enumerate()
        let defaultID = defaultInputID()
        lock.lock()
        let previousUIDs = _preferredUIDs
        if let update { _preferredUIDs = update(previousUIDs) }
        let resolved = Self.resolve(
            preferredUIDs: _preferredUIDs, devices: list, systemDefaultID: defaultID)
        let changed = list != _devices || resolved != _effective
            || _preferredUIDs != previousUIDs
        _devices = list
        _effective = resolved
        let uids = _preferredUIDs
        let callback = _onChange
        lock.unlock()
        refreshLock.unlock()
        if changed { callback?() }
        return uids
    }
}

// MARK: - The real hardware

/// The Core Audio calls behind `MicrophoneStore`'s seams. Kept as free
/// functions on an enum so the store's logic never mentions an
/// `AudioObjectPropertyAddress`.
enum CoreAudioInputs {
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// Every device with at least one input stream, as itself — virtual
    /// devices and user-made aggregates (Audio MIDI Setup) included. Two kinds
    /// are skipped. A device whose UID cannot be read: without a UID it cannot
    /// be preferred, and it is not routable by anything `Config.microphones`
    /// could hold. And a device `isListed` rejects.
    static func devices() -> [MicrophoneStore.Device] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &ids) == noErr
        else { return [] }

        return ids.compactMap { id in
            guard inputChannelCount(of: id) > 0,
                  let uid = stringProperty(of: id, selector: kAudioDevicePropertyDeviceUID),
                  isListed(uid: uid)
            else { return nil }
            let name = stringProperty(of: id, selector: kAudioObjectPropertyName) ?? uid
            return MicrophoneStore.Device(id: id, uid: uid, name: name)
        }
    }

    /// Whether a device with this UID belongs in the device list. False only
    /// for `CADefaultDeviceAggregate-<pid>-<n>`, the private aggregate Core
    /// Audio creates for a process's default-device I/O: it is not a
    /// microphone anyone means to pick, and it is created and destroyed with
    /// its process, so no config could usefully name it. Keeping it out of
    /// the list also keeps it out of the menu and out of `resolve`. The test
    /// is the UID prefix rather than the device type, because aggregates the
    /// user built are real choices and stay listed.
    static func isListed(uid: String) -> Bool {
        !uid.hasPrefix("CADefaultDeviceAggregate")
    }

    /// The system default input, or nil when there is none. Read-only: ara
    /// never *sets* the system default.
    static func defaultInputID() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// Registers for device-list and default-input changes; returns the
    /// removal. The same block and queue are used for add and remove because
    /// Core Audio matches listeners by identity.
    static func listen(_ onEvent: @escaping () -> Void) -> () -> Void {
        let queue = DispatchQueue(label: "ara.microphone-store.listener")
        let block: AudioObjectPropertyListenerBlock = { _, _ in onEvent() }
        var devicesAddr = address(kAudioHardwarePropertyDevices)
        var defaultAddr = address(kAudioHardwarePropertyDefaultInputDevice)
        // Registration on the system object does not fail in practice; a
        // nonzero status here would only mean events stop arriving, which
        // degrades to the pre-listener behaviour (state as of startup).
        _ = AudioObjectAddPropertyListenerBlock(systemObject, &devicesAddr, queue, block)
        _ = AudioObjectAddPropertyListenerBlock(systemObject, &defaultAddr, queue, block)
        return {
            var devicesAddr = address(kAudioHardwarePropertyDevices)
            var defaultAddr = address(kAudioHardwarePropertyDefaultInputDevice)
            _ = AudioObjectRemovePropertyListenerBlock(systemObject, &devicesAddr, queue, block)
            _ = AudioObjectRemovePropertyListenerBlock(systemObject, &defaultAddr, queue, block)
        }
    }

    /// Total input channels across the device's input stream configuration.
    /// This is the "is it an input device" test: output-only devices report a
    /// zero-buffer list under the input scope.
    private static func inputChannelCount(of id: AudioDeviceID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration,
                           scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr,
              size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Reads a CFString property (UID, name). The API hands back a +1
    /// reference which ARC releases when `value` goes out of scope.
    private static func stringProperty(
        of id: AudioDeviceID, selector: AudioObjectPropertySelector
    ) -> String? {
        var addr = address(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        guard status == noErr else { return nil }
        return value as String
    }
}
