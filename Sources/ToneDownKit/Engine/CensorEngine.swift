import CoreAudio
import Foundation

/// Runs the live pipeline: system audio tap → delay line → output device,
/// with the speech detector flagging words in between.
///
/// When ToneDown's audio driver is installed, the engine also makes the
/// driver's sync device the default output and reports the delay as its
/// latency, so video players hold the picture back to match the sound.
@MainActor
public final class CensorEngine {
    public enum Status: Equatable, Sendable {
        case stopped
        case starting
        case running(TapPlaybackSession.Info)
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .starting, .running: true
            default: false
            }
        }
    }

    /// Whether players are being told about the delay.
    public enum SyncState: Equatable, Sendable {
        /// Off in settings, or ToneDown isn't running.
        case off
        /// The driver isn't installed (or is too old).
        case unavailable
        /// The picture is held back to match the sound.
        case active
        /// A call app is using the microphone; the real device is the default
        /// output until the call ends so the call isn't affected.
        case pausedForCall
        case failed(String)
    }

    /// How ToneDown is finding the words in what is playing right now.
    public enum Method: Equatable, Sendable {
        /// Listening live: the recognizer hears each word as it is captured.
        case listening
        /// A local file is playing and ToneDown has already listened to it.
        case readingAhead(title: String)
        /// Captions or lyrics for what is playing are known, and ToneDown follows along.
        case following(title: String)
    }

    private static let log = Log("engine")
    private static let realDeviceKey = "sync.realOutputDeviceUID"

    public private(set) var status: Status = .stopped {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }
    public private(set) var syncState: SyncState = .off {
        didSet { if syncState != oldValue { onSyncStateChange?(syncState) } }
    }
    public var onStatusChange: ((Status) -> Void)?
    public var onSyncStateChange: ((SyncState) -> Void)?
    public var onEvent: ((DetectorEvent) -> Void)?

    public private(set) var method: Method = .listening {
        didSet { if method != oldValue { onMethodChange?(method) } }
    }
    public var onMethodChange: ((Method) -> Void)?
    /// What read-ahead is doing with local files.
    public private(set) var readAheadStatus = ReadAhead.Status() {
        didSet { if readAheadStatus != oldValue { onReadAheadChange?(readAheadStatus) } }
    }
    public var onReadAheadChange: ((ReadAhead.Status) -> Void)?
    /// The delay in force right now, in seconds.
    public private(set) var currentDelay: Double {
        didSet { if currentDelay != oldValue { onDelayChange?(currentDelay) } }
    }
    public var onDelayChange: ((Double) -> Void)?
    /// The frontmost app's process, if the host can tell. A file open in the
    /// frontmost player is read before it starts playing.
    public var frontmostProcess: (@MainActor () -> pid_t?)?

    public private(set) var settings: ToneDownSettings
    public private(set) var core: CensorCore?
    /// Arbitrates the censor mask between the live detector and marks known ahead.
    public private(set) var board: MarkBoard?
    /// Seconds of playback the delay line has rendered while censoring.
    public var censoredSeconds: Double { core?.censoredSeconds ?? 0 }
    /// The device ToneDown plays on (not the sync device).
    public var outputDevice: AudioObjectID? { session?.outputDevice }

    private var session: TapPlaybackSession?
    private var sync: SyncOutput?
    private var detector: SpeechWindowDetector?
    private var detectorTask: Task<Void, Never>?
    private let lookahead: LookaheadService?
    private var readAhead: ReadAhead?
    private var readAheadTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var deviceListener: PropertyListener?
    private var aliveListener: PropertyListener?
    private var serviceListener: PropertyListener?
    private var restartTask: Task<Void, Never>?
    private var latencyTask: Task<Void, Never>?
    private var callGuardTask: Task<Void, Never>?
    private var generation = 0
    /// Processes (and their children) whose sound skips the delay right now
    /// because ToneDown already hears it ahead another way: a browser whose
    /// playing videos the extension covers. Not saved; the extension reports it live.
    public private(set) var bypassRoots: Set<pid_t> = []

    /// `lookahead` is the service that listens to audio ahead of time; with
    /// it the engine reads local files ahead of their players.
    public init(settings: ToneDownSettings, lookahead: LookaheadService? = nil) {
        self.settings = settings
        self.lookahead = lookahead
        currentDelay = settings.effectiveDelay
    }

    // MARK: Lifecycle

    /// Loads the speech model, then starts capturing. Audio is only rerouted
    /// once the detector is able to work.
    public func start() async {
        guard !status.isActive else { return }
        generation += 1
        let generation = self.generation
        status = .starting
        do {
            try await SpeechWindowDetector.prewarm(locale: settings.detector.locale)
        } catch {
            status = .failed("Couldn't load the speech model: \(error.localizedDescription)")
            return
        }
        guard generation == self.generation else { return }   // stopped meanwhile
        do {
            let device = try Self.realOutputDevice()
            let useSync = settings.syncPicture && SyncOutput.isCompatible
            let session = try TapPlaybackSession(outputDevice: device, excludedBundleIDs: settings.excludedBundleIDs,
                                                 passThroughExcluded: useSync)
            let core = CensorCore(sampleRate: session.info.sampleRate, capacitySeconds: 20)
            configure(core, with: settings)

            let board = MarkBoard(core: core)
            let scriptSession = ScriptSession(core: core, board: board, filter: settings.filter) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    switch event {
                    case .following(let status):
                        self.scriptMethod = status.map { .following(title: $0.title) }
                        self.updateMethod()
                    case .censored(let censored):
                        self.emit(censored)
                    }
                }
            }
            scriptSession.setScripts(scripts)
            let pads = (before: settings.detector.padBeforeSeconds, after: settings.detector.padAfterSeconds)
            let tuning = CutoffTracker.Tuning.suited(to: settings.effectiveDelay)
            let detector = SpeechWindowDetector(core: core, board: board, configuration: settings.detector,
                                                filter: settings.filter,
                                                policy: .suited(to: settings.effectiveDelay),
                                                tuning: tuning,
                                                onWords: { window in
                                                    scriptSession.ingest(window, padBefore: pads.before, padAfter: pads.after, hold: window.hold)
                                                }) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    if case .censored(let censored) = event { self.emit(censored) } else { self.onEvent?(event) }
                }
            }
            self.scriptSession = scriptSession
            try session.start(core: core)
            session.setBypass(roots: bypassRoots)

            self.session = session
            self.core = core
            self.board = board
            self.detector = detector
            detectorTask = Task.detached(priority: .userInitiated) { await detector.run() }
            currentDelay = settings.effectiveDelay
            if let lookahead, settings.readAheadFiles {
                startReadAhead(core: core, board: board, service: lookahead, generation: generation)
            }
            if settings.lookUpOnline { startLookups(generation: generation) }
            if settings.lookUpOnline, settings.identifyMusic { startMusicIdentification(core: core, generation: generation) }

            if useSync {
                await startSync(session: session, core: core, generation: generation)
            } else {
                syncState = settings.syncPicture ? .unavailable : .off
            }
            guard generation == self.generation else { return }
            watch(device: device)
            status = .running(session.info)
            Self.log.info("Engine running on \(session.info.outputDeviceName, privacy: .public)")
        } catch {
            Self.log.error("Engine failed to start: \(error.localizedDescription, privacy: .public)")
            teardown()
            status = .failed(error.localizedDescription)
        }
    }

    public func stop() {
        generation += 1
        restartTask?.cancel()
        restartTask = nil
        if status.isActive || isFailed { Self.log.info("Engine stopped") }
        teardown()
        status = .stopped
    }

    /// Stops and starts again, e.g. after the output device changed.
    public func restart() {
        guard status.isActive || isFailed else { return }
        teardown()
        status = .stopped
        Task { await start() }
    }

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    private func teardown() {
        // Hand the default output back first, while ToneDown is still playing.
        callGuardTask?.cancel()
        callGuardTask = nil
        latencyTask?.cancel()
        latencyTask = nil
        sync?.deactivate()
        sync = nil
        syncState = .off
        session?.stop()
        session = nil
        detectorTask?.cancel()
        detectorTask = nil
        detector = nil
        probeTask?.cancel()
        probeTask = nil
        lookupTask?.cancel()
        lookupTask = nil
        lookupNotAllowed = []
        shazamTask?.cancel()
        shazamTask = nil
        lookupScripts = []
        shazamScripts = []
        readAheadTask?.cancel()
        readAheadTask = nil
        if let readAhead {
            Task { await readAhead.closeAll() }
        }
        readAhead = nil
        readAheadStatus = ReadAhead.Status()
        scriptSession = nil
        scriptMethod = nil
        recentBleeps.removeAll()
        method = .listening
        board = nil
        core = nil
        deviceListener = nil
        aliveListener = nil
        serviceListener = nil
    }

    // MARK: Read-ahead

    private func startReadAhead(core: CensorCore, board: MarkBoard, service: LookaheadService, generation: Int) {
        let readAhead = ReadAhead(core: core, board: board, service: service) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                switch event {
                case .status(let status): self.readAheadChanged(status)
                case .censored(let censored): self.emit(censored)
                case .captions(let words):
                    // Only while the live detector rests; otherwise it writes the captions.
                    if self.detector?.isPaused == true { self.onEvent?(.captions(words)) }
                }
            }
        }
        self.readAhead = readAhead
        readAheadTask = Task.detached(priority: .userInitiated) { await readAhead.run() }
        // Once a second: which media files do the apps that are playing (or in front) have open?
        probeTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == generation, let session = self.session else { return }
                var pids = session.playingProcessIDs
                if let front = self.frontmostProcess?(), front != getpid() { pids.append(front) }
                let urls = await Task.detached(priority: .utility) { MediaFileProbe.openMediaFiles(ofAny: pids) }.value
                await readAhead.setCandidates(urls)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Captions and lyrics

    /// Apps ToneDown asked about what they're playing and wasn't allowed to (bundle IDs).
    public private(set) var lookupNotAllowed: [String] = [] {
        didSet { if lookupNotAllowed != oldValue { onLookupChange?(lookupNotAllowed) } }
    }
    public var onLookupChange: (([String]) -> Void)?
    public let whatsPlaying = WhatsPlaying()
    private var lookupTask: Task<Void, Never>?

    /// Every couple of seconds: what are the apps making sound playing, and is there text for it?
    private func startLookups(generation: Int) {
        let whatsPlaying = self.whatsPlaying
        lookupTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == generation, let session = self.session else { return }
                let result = await whatsPlaying.scripts(playingBundleIDs: session.playingBundleIDs)
                guard self.generation == generation, !Task.isCancelled else { return }
                self.lookupScripts = result.scripts
                self.setScripts(self.lookupScripts + self.shazamScripts)
                self.lookupNotAllowed = result.notAllowed
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var lookupScripts: [Script] = []
    private var shazamScripts: [Script] = []
    private var shazamTask: Task<Void, Never>?
    private let musicIdentifier = MusicIdentifier()
    /// Why Shazam can't be used, once it has refused.
    public private(set) var musicIdentificationProblem: String? {
        didSet { if musicIdentificationProblem != oldValue { onMusicIdentificationChange?(musicIdentificationProblem) } }
    }
    public var onMusicIdentificationChange: ((String?) -> Void)?

    /// While nothing is known about what is playing, ask Shazam now and then
    /// whether it is a song, and fetch the song's lyrics if so.
    private func startMusicIdentification(core: CensorCore, generation: Int) {
        let identifier = musicIdentifier
        let whatsPlaying = self.whatsPlaying
        shazamTask = Task { [weak self] in
            var lastSong: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard let self, self.generation == generation else { return }
                // Worth asking only when ToneDown is listening blind to something audible.
                guard self.method == .listening else { continue }
                let rate = core.sampleRate
                let frames = Int(8 * rate)
                let start = core.writePosition - Int64(frames)
                guard start > 0, !Self.isQuiet(core, from: start, frames: frames) else { continue }
                var samples = [Float](repeating: 0, count: frames)
                guard let read = samples.withUnsafeMutableBufferPointer({ core.readMono(from: start, into: $0.baseAddress!, count: frames) }),
                      read == frames else { continue }
                switch await identifier.identify(samples, rate: rate) {
                case .song(let song):
                    let name = "\(song.artist) - \(song.title)"
                    guard name != lastSong else { continue }
                    lastSong = name
                    let lyrics = await whatsPlaying.lyrics(title: song.title, artist: song.artist)
                    guard self.generation == generation, !Task.isCancelled else { return }
                    self.shazamScripts = lyrics.map { [$0] } ?? []
                    self.setScripts(self.lookupScripts + self.shazamScripts)
                case .noMatch:
                    continue
                case .unavailable(let reason):
                    guard self.generation == generation else { return }
                    self.musicIdentificationProblem = reason
                    if await identifier.unavailableReason != nil { return }   // it won't start working: stop asking
                }
            }
        }
    }

    private func readAheadChanged(_ status: ReadAhead.Status) {
        readAheadStatus = status
        updateMethod()
    }

    /// Picks the best method on offer and tells the live detector whether it is needed.
    private func updateMethod() {
        let status = readAheadStatus
        let covered = status.phase == .following && status.covered
        // While read-ahead has listened to the sound about to play, nobody needs to listen live.
        detector?.isPaused = covered
        method = covered ? .readingAhead(title: status.title ?? "") : scriptMethod ?? .listening
    }

    /// Set while captions or lyrics are being followed.
    private var scriptMethod: Method?
    private var scriptSession: ScriptSession?
    /// Texts on offer for what may be playing. Kept across restarts of the engine.
    public private(set) var scripts: [Script] = []

    /// Offers captions or lyrics for what may be playing. ToneDown follows
    /// whichever one matches what it hears.
    public func setScripts(_ scripts: [Script]) {
        guard scripts != self.scripts else { return }
        self.scripts = scripts
        scriptSession?.setScripts(scripts)
        if scripts.isEmpty, scriptMethod != nil {
            scriptMethod = nil
            updateMethod()
        }
    }

    /// Bleeps reported lately, so a word found two ways is counted once.
    private var recentBleeps: [(range: Range<Int64>, at: ContinuousClock.Instant)] = []

    private func emit(_ censored: CensorEvent) {
        let now = ContinuousClock.now
        recentBleeps.removeAll { now - $0.at > .seconds(8) }
        let length = max(censored.range.count, 1)
        for recent in recentBleeps {
            let overlap = min(recent.range.upperBound, censored.range.upperBound) - max(recent.range.lowerBound, censored.range.lowerBound)
            if overlap * 3 >= min(length, max(recent.range.count, 1)) { return }
        }
        recentBleeps.append((censored.range, now))
        onEvent?(.censored(censored))
    }

    // MARK: Delay

    /// Applies a new delay at once. Players are told the new latency once a
    /// dragged slider has settled.
    private func setDelay(_ seconds: Double) {
        guard let core else { return }
        core.delaySeconds = seconds
        currentDelay = seconds
        detector?.update(policy: .suited(to: seconds))
        detector?.update(tuning: .suited(to: seconds))
        if sync != nil, session != nil { scheduleLatencyUpdate() }
        Self.log.info("Delay is now \(seconds, format: .fixed(precision: 2)) s")
    }

    /// The loudest captured sample from `start` on, over `frames` frames (or
    /// as much of that as has been captured).
    static func peak(_ core: CensorCore, from start: Int64, frames: Int) -> Float {
        let from = max(0, start)
        let available = Int(max(0, min(Int64(frames), core.writePosition - from)))
        guard available > 0 else { return 0 }
        var buffer = [Float](repeating: 0, count: available)
        guard let read = buffer.withUnsafeMutableBufferPointer({ core.readMono(from: from, into: $0.baseAddress!, count: available) }),
              read > 0 else { return 0 }
        var peak: Float = 0
        for i in 0..<read { peak = max(peak, abs(buffer[i])) }
        return peak
    }

    /// Whether the captured sound from `start` on is silence.
    static func isQuiet(_ core: CensorCore, from start: Int64, frames: Int) -> Bool {
        peak(core, from: start, frames: frames) < 0.003
    }

    // MARK: Bypass

    /// Takes these processes and their children off the delayed path (or puts
    /// them back, with an empty set), live, without restarting the taps.
    public func setBypass(_ roots: Set<pid_t>) {
        guard roots != bypassRoots else { return }
        bypassRoots = roots
        session?.setBypass(roots: roots)
        Self.log.info("Delay bypass: \(roots.isEmpty ? "none" : roots.sorted().map(String.init).joined(separator: ", "), privacy: .public)")
    }

    /// Drops the delayed sound that hasn't played yet, so an app that just left
    /// the delayed path isn't heard twice (live, then delayed). Skipped while
    /// another app on the delayed path is playing: cutting it off would be worse.
    public func flushDelayed() {
        guard let session, let core else { return }
        if session.delayedAppIsPlaying {
            Self.log.info("Not flushing the delay line: another app is playing")
            return
        }
        core.flush()
        Self.log.info("Flushed the delay line")
    }

    /// Whether ToneDown is delaying sound right now (the tap is running).
    public var isDelaying: Bool {
        if case .running = status { return true }
        return false
    }

    // MARK: Picture sync

    private func startSync(session: TapPlaybackSession, core: CensorCore, generation: Int) async {
        do {
            let sync = try SyncOutput(realDevice: session.outputDevice)
            sync.onSoftwareGain = { [weak core] gain in core?.setOutputGain(gain) }
            try await sync.activate(latencySeconds: syncLatency(session: session))
            guard generation == self.generation else {
                sync.deactivate()   // stopped while the device was coming up
                return
            }
            self.sync = sync
            syncState = .active
            if let uid = try? session.outputDevice.deviceUID() {
                UserDefaults.standard.set(uid, forKey: Self.realDeviceKey)
            }
            startCallGuard()
        } catch {
            Self.log.error("Sync device unavailable: \(error.localizedDescription, privacy: .public)")
            syncState = .failed(error.localizedDescription)
        }
    }

    /// What players should add to their audio clock: the delay line plus
    /// the path from the tap to the speaker.
    private func syncLatency(session: TapPlaybackSession) -> Double {
        currentDelay + session.pathLatencySeconds
    }

    /// Calls must not be affected by the reported latency (echo cancellation
    /// and call video both use it), so while an excluded app is using the
    /// microphone the real device goes back to being the default output.
    private func startCallGuard() {
        callGuardTask?.cancel()
        callGuardTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let session = self.session, let sync = self.sync else { return }
                let inCall = session.excludedProcesses.contains { $0.isRunningInput }
                if inCall, self.syncState == .active {
                    Self.log.info("Call in progress: handing the default output back")
                    self.syncState = .pausedForCall
                    sync.stepAside()
                } else if !inCall, self.syncState == .pausedForCall {
                    Self.log.info("Call ended: keeping the picture in sync again")
                    self.syncState = .active
                    sync.resume()
                } else if self.syncState == .active, !sync.isActiveDefault,
                          (try? AudioObjectID.defaultOutputDevice()) == session.outputDevice {
                    // Something switched the output back to the speakers we
                    // already play on (another device would have restarted
                    // us). Players would lose sync, so take it back.
                    Self.log.info("Default output moved to the speakers: reclaiming it for sync")
                    sync.resume()
                }
            }
        }
    }

    /// The device to play on: the default output, unless that is our own sync
    /// device (left behind by a crash, or set by hand).
    static func realOutputDevice() throws -> AudioObjectID {
        let current = try AudioObjectID.defaultOutputDevice()
        if current.isValid && !SyncOutput.isSyncDevice(current) { return current }
        if let uid = UserDefaults.standard.string(forKey: realDeviceKey) {
            let device = AudioObjectID.translate(kAudioHardwarePropertyTranslateUIDToDevice, uid)
            if device.isValid && device.isAlive() { return device }
        }
        let builtIn = AudioObjectID.translate(kAudioHardwarePropertyTranslateUIDToDevice, "BuiltInSpeakerDevice")
        if builtIn.isValid { return builtIn }
        for device in AudioObjectID.outputDevices() where !SyncOutput.isSyncDevice(device) { return device }
        throw CoreAudioError("Finding an output device", kAudioHardwareBadDeviceError)
    }

    // MARK: Settings

    /// Applies new settings, live where possible.
    public func apply(_ newSettings: ToneDownSettings) {
        let old = settings
        settings = newSettings
        guard status.isActive else { return }
        if let core {
            core.setMode(newSettings.mode)
            core.setBeep(frequency: newSettings.beepFrequency, level: newSettings.beepVolume)
        }
        if old.filter != newSettings.filter {
            detector?.update(filter: newSettings.filter)
            scriptSession?.update(filter: newSettings.filter)
        }
        if old.detector != newSettings.detector { detector?.update(configuration: newSettings.detector) }
        if old.effectiveDelay != newSettings.effectiveDelay { setDelay(newSettings.effectiveDelay) }
        if old.lookUpOnline, !newSettings.lookUpOnline { setScripts([]) }
        if old.excludedBundleIDs != newSettings.excludedBundleIDs
            || old.detector.localeIdentifier != newSettings.detector.localeIdentifier
            || old.syncPicture != newSettings.syncPicture
            || old.readAheadFiles != newSettings.readAheadFiles
            || old.lookUpOnline != newSettings.lookUpOnline
            || old.identifyMusic != newSettings.identifyMusic {
            scheduleRestart(after: .milliseconds(300))
        }
    }

    private func configure(_ core: CensorCore, with settings: ToneDownSettings) {
        core.delaySeconds = settings.effectiveDelay
        core.setMode(settings.mode)
        core.setBeep(frequency: settings.beepFrequency, level: settings.beepVolume)
    }

    /// The reported latency is part of the device's IO configuration, so a
    /// change makes players re-sync. Wait for the slider to settle first.
    private func scheduleLatencyUpdate() {
        latencyTask?.cancel()
        latencyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let session = self.session, let sync = self.sync else { return }
            sync.update(latencySeconds: self.syncLatency(session: session))
        }
    }

    // MARK: Device changes

    private func watch(device: AudioObjectID) {
        deviceListener = PropertyListener(object: .system,
                                          selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            Task { @MainActor in self?.defaultOutputChanged() }
        }
        aliveListener = PropertyListener(object: device, selector: kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            Task { @MainActor in self?.scheduleRestart(after: .milliseconds(250)) }
        }
        // Core Audio restarted (driver install, or a crash): every tap and
        // aggregate is gone, so build them again.
        serviceListener = PropertyListener(object: .system,
                                           selector: kAudioHardwarePropertyServiceRestarted) { [weak self] in
            Task { @MainActor in self?.scheduleRestart(after: .milliseconds(800)) }
        }
    }

    private func defaultOutputChanged() {
        guard let current = try? AudioObjectID.defaultOutputDevice(), current.isValid else { return }
        // Our own switches: to the sync device, or back to the device we play
        // on (when stopping, restarting or pausing for a call). Notifications
        // can arrive after a restart has begun, when there's no session yet.
        if SyncOutput.isSyncDevice(current) { return }
        guard let session, current != session.outputDevice else { return }
        // Someone picked another output: follow it.
        scheduleRestart(after: .milliseconds(250))
    }

    private func scheduleRestart(after delay: Duration) {
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            Self.log.info("Restarting engine (device or configuration change)")
            self.restart()
        }
    }

    // MARK: Telemetry

    /// Diagnostics for sync calibration: timestamps clicks in ToneDown's output.
    public func setOutputProbe(_ enabled: Bool) { session?.probeEnabled = enabled }
    public var outputProbeClicks: [UInt64] { session?.probeClicks ?? [] }
    public var outputProbeCycle: (now: UInt64, input: UInt64, output: UInt64, flags: UInt64)? { session?.probeCycleTimes }
    public var ioGapSeconds: Double { session?.ioGapSeconds ?? 0 }
    /// Extra output latency of the real device beyond its IO timestamps
    /// (device plus stream latency), in seconds.
    public var outputDeviceLatency: Double {
        guard let session else { return 0 }
        return SyncOutput.speakerLatency(of: session.outputDevice, sampleRate: session.info.sampleRate)
    }

    public var playPosition: Int64 { core?.playPosition ?? 0 }
    public var sampleRate: Double { core?.sampleRate ?? 48_000 }

    public func takePeaks() -> (input: Float, output: Float) {
        guard let core else { return (0, 0) }
        return (core.takeInputPeak(), core.takeOutputPeak())
    }
}
