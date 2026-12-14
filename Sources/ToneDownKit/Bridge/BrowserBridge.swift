import Foundation

/// Serves ToneDown's browser extension.
///
/// The extension can't open sockets, so it talks to a native messaging host
/// (`tonedown-bridge`) that the browser starts, and the host relays bytes to
/// this Unix socket unchanged. Messages therefore use native messaging framing:
/// a 32-bit length in native byte order, then that many bytes of UTF-8 JSON.
///
/// Page to app: `hello`, `open`, `track`, `append`, `abort`, `state`, `close`, `bleeped`, `coverage`.
/// App to page: `hello`, `settings`, `marks`.
public final class BrowserBridge: @unchecked Sendable {
    /// What pages need to bleep.
    public struct PageSettings: Sendable, Equatable {
        public var enabled: Bool
        public var mode: CensorMode
        public var beepFrequency: Double
        public var beepVolume: Double

        public init(enabled: Bool, mode: CensorMode, beepFrequency: Double, beepVolume: Double) {
            self.enabled = enabled
            self.mode = mode
            self.beepFrequency = beepFrequency
            self.beepVolume = beepVolume
        }

        var json: [String: Any] {
            ["enabled": enabled, "mode": mode.rawValue, "beepFrequency": beepFrequency, "beepVolume": beepVolume]
        }
    }

    /// A video ToneDown is listening to in a browser.
    public struct Video: Sendable, Equatable {
        public var connection: Int
        public var media: String
        public var url: String
        public var title: String
        public var failure: String?

        public init(connection: Int, media: String, url: String, title: String, failure: String? = nil) {
            self.connection = connection
            self.media = media
            self.url = url
            self.title = title
            self.failure = failure
        }
    }

    /// The browser on the other end of a connection: the native host's parent process.
    public struct Browser: Sendable, Equatable {
        public var pid: pid_t
        public var bundleID: String?
        public var name: String
    }

    /// What a connection's pages may do. Routing a video through WebAudio is
    /// only safe while that browser's sound skips ToneDown's delay (or nothing
    /// is being delayed): Chrome doesn't hold back the picture of a routed video
    /// for the output latency, so a delayed route would put sound 2 s behind.
    public struct Routing: Sendable, Equatable {
        public var allowed: Bool
        /// Whether this browser's sound goes through ToneDown's delay right now.
        public var delayed: Bool

        public init(allowed: Bool, delayed: Bool) {
            self.allowed = allowed
            self.delayed = delayed
        }
    }

    public enum Event: Sendable {
        case connected(Int, browser: Browser?)
        case disconnected(Int)
        /// A browser's media, summed over its tabs: videos ToneDown gates in the
        /// page, and audible media it doesn't (encrypted, plain files, pages the
        /// extension can't reach).
        case coverage(Int, browser: Browser?, covered: Int, ready: Int, uncovered: Int, playing: Int)
        case videosChanged([Video])
        /// A marked word reached the speakers (bleeped). `late` means part of it
        /// played before the mark arrived.
        case bleeped(LookaheadMark, video: Video, late: Bool)
    }

    private static let log = Log("bridge")

    /// `~/Library/Application Support/ToneDown/bridge.sock`. The native host computes the same path.
    public static var socketURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ToneDown", isDirectory: true)
            .appendingPathComponent("bridge.sock")
    }

    public let service: LookaheadService
    public var onEvent: (@Sendable (Event) -> Void)?

    private let lock = NSLock()
    private var settings: PageSettings
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [Int: Connection] = [:]
    private var videos: [LookaheadKey: Video] = [:]
    private var routing: [Int: Routing] = [:]
    /// Whether pages of connections the app hasn't decided on yet may route.
    /// True without a tap running (`tonedown-cli serve`, or the system filter off).
    private var routingAllowedByDefault = true
    private var nextConnection = 1
    private let path: String

    public init(service: LookaheadService, settings: PageSettings, socketPath: String? = nil) {
        self.service = service
        self.settings = settings
        path = socketPath ?? Self.socketURL.path
    }

    deinit { stop() }

    // MARK: Lifecycle

    public func start() throws {
        guard listener < 0 else { return }
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if Self.isServing(path) {
            throw BridgeError("Another copy of ToneDown is already serving the browser extension.")
        }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError("socket() failed: \(String(cString: strerror(errno)))") }
        var address = try Self.address(for: path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw BridgeError("Can't listen on \(path): \(message)")
        }
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        let socketPath = path
        source.setCancelHandler {
            close(fd)
            unlink(socketPath)
        }
        source.resume()
        acceptSource = source
        Self.log.info("Browser bridge listening on \(self.path, privacy: .public)")
    }

    public func stop() {
        // The cancel handler closes the listening socket and removes its file.
        acceptSource?.cancel()
        acceptSource = nil
        listener = -1
        let open = lock.withLock { Array(connections.values) }
        for connection in open { connection.close() }
    }

    /// Sends new settings to every page (and turns bleeping on or off).
    public func update(settings: PageSettings) {
        let open: [Connection] = lock.withLock {
            guard settings != self.settings else { return [] }
            self.settings = settings
            return Array(connections.values)
        }
        for connection in open { connection.send(["type": "settings", "settings": settingsJSON(for: connection.id)]) }
    }

    /// Tells one connection's pages whether they may route video through
    /// WebAudio, and whether the browser is skipping the delay.
    public func setRouting(_ connection: Int, _ value: Routing) {
        let target: Connection? = lock.withLock {
            guard routing[connection] != value else { return nil }
            routing[connection] = value
            return connections[connection]
        }
        target?.send(["type": "settings", "settings": settingsJSON(for: connection)])
    }

    /// Sets whether routing is safe for connections not yet decided on: while
    /// ToneDown delays sound, only once the browser can be taken off the delay.
    public func setRoutingAllowedByDefault(_ allowed: Bool) {
        lock.withLock { routingAllowedByDefault = allowed }
    }

    private func settingsJSON(for connection: Int) -> [String: Any] {
        let (base, route) = lock.withLock {
            (settings, routing[connection]
                ?? Routing(allowed: routingAllowedByDefault || connections[connection]?.browser != nil,
                           delayed: !routingAllowedByDefault))
        }
        var json = base.json
        json["allowRouting"] = route.allowed
        json["delayed"] = route.delayed
        return json
    }

    public var currentVideos: [Video] { lock.withLock { Array(videos.values) } }
    public var connectionCount: Int { lock.withLock { connections.count } }

    // MARK: Connections

    private func acceptConnection() {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let id = lock.withLock {
            defer { nextConnection += 1 }
            return nextConnection
        }
        let connection = Connection(id: id, fd: fd)
        // The native host is a child of the browser that started it.
        if let host = ProcessTree.peer(of: fd) {
            let pid = ProcessTree.parent(of: host)
            if pid > 1 {
                let bundle = ProcessTree.bundle(of: pid)
                connection.browser = Browser(pid: pid, bundleID: bundle?.bundleIdentifier,
                                             name: (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                                                 ?? bundle?.bundleURL.deletingPathExtension().lastPathComponent ?? "browser")
            }
        }
        lock.withLock { connections[id] = connection }

        let (stream, continuation) = AsyncStream<[String: Any]>.makeStream(bufferingPolicy: .unbounded)
        // One task handles a connection's messages in order.
        Task.detached(priority: .userInitiated) { [weak self] in
            for await message in stream { await self?.handle(message, from: connection) }
            await self?.closed(connection)
        }
        let reader = Thread {
            while let message = connection.readMessage() {
                continuation.yield(message)
            }
            continuation.finish()
        }
        reader.name = "ToneDown bridge \(id)"
        reader.start()
    }

    private func closed(_ connection: Connection) async {
        connection.close()
        let (changed, list): (Bool, [Video]) = lock.withLock {
            connections[connection.id] = nil
            routing[connection.id] = nil
            let before = videos.count
            videos = videos.filter { $0.key.connection != connection.id }
            return (videos.count != before, Array(videos.values))
        }
        await service.closeConnection(connection.id)
        onEvent?(.disconnected(connection.id))
        if changed { onEvent?(.videosChanged(list)) }
        Self.log.info("Browser connection \(connection.id) closed")
    }

    private func handle(_ message: [String: Any], from connection: Connection) async {
        guard let type = message["type"] as? String else { return }
        let key = (message["media"] as? String).map { LookaheadKey(connection: connection.id, media: $0) }
        switch type {
        case "hello":
            connection.send(["type": "hello", "app": Self.appVersion, "settings": settingsJSON(for: connection.id)])
            Self.log.info("Browser connected: \(connection.browser?.name ?? "unknown", privacy: .public) (connection \(connection.id))")
            onEvent?(.connected(connection.id, browser: connection.browser))

        case "coverage":
            let covered = max(0, (message["covered"] as? NSNumber)?.intValue ?? 0)
            let uncovered = max(0, (message["uncovered"] as? NSNumber)?.intValue ?? 0)
            let playing = max(0, (message["playing"] as? NSNumber)?.intValue ?? 0)
            let ready = max(0, (message["ready"] as? NSNumber)?.intValue ?? 0)
            onEvent?(.coverage(connection.id, browser: connection.browser, covered: covered, ready: ready,
                               uncovered: uncovered, playing: playing))

        case "open":
            guard let key else { return }
            let video = Video(connection: connection.id, media: key.media,
                              url: message["url"] as? String ?? "", title: message["title"] as? String ?? "")
            let list = lock.withLock {
                videos[key] = video
                return Array(videos.values)
            }
            onEvent?(.videosChanged(list))
            await service.open(key) { [weak self, weak connection] update in
                connection?.send(Self.marksMessage(media: key.media, update: update))
                if let failure = update.failure { self?.noteFailure(key, failure) }
            }

        case "track":
            guard let key, let track = message["track"] as? String, let mime = message["mime"] as? String else { return }
            await service.addTrack(key, track: track, mimeType: mime)

        case "append":
            guard let key, let track = message["track"] as? String, let base64 = message["data"] as? String,
                  let data = Data(base64Encoded: base64) else { return }
            let offset = Self.finite(message["offset"]) ?? 0
            await service.append(key, track: track, bytes: [UInt8](data), timestampOffset: offset)

        case "abort":
            guard let key, let track = message["track"] as? String else { return }
            await service.abort(key, track: track)

        case "state":
            guard let key else { return }
            // Pages are untrusted input: keep every number finite and sane.
            guard let time = Self.finite(message["time"]) else { return }
            let rate = min(max(Self.finite(message["rate"]) ?? 1, 0.0625), 16)
            let paused = message["paused"] as? Bool ?? true
            let duration = Self.finite(message["duration"]).flatMap { $0 > 0 ? $0 : nil }
            await service.updatePlayhead(key, time: time, rate: rate, paused: paused, duration: duration)

        case "close":
            guard let key else { return }
            let list = lock.withLock {
                videos[key] = nil
                return Array(videos.values)
            }
            await service.close(key)
            onEvent?(.videosChanged(list))

        case "bleeped":
            guard let key, let video = lock.withLock({ videos[key] }),
                  let start = Self.finite(message["start"]), let end = Self.finite(message["end"]) else { return }
            let mark = LookaheadMark(start: start, end: end,
                                     category: ProfanityCategory(rawValue: message["category"] as? String ?? "") ?? .strong,
                                     masked: message["masked"] as? String ?? "", source: .speech)
            onEvent?(.bleeped(mark, video: video, late: message["late"] as? Bool ?? false))

        default:
            break
        }
    }

    private func noteFailure(_ key: LookaheadKey, _ failure: String) {
        let list: [Video]? = lock.withLock {
            guard var video = videos[key], video.failure != failure else { return nil }
            video.failure = failure
            videos[key] = video
            return Array(videos.values)
        }
        if let list { onEvent?(.videosChanged(list)) }
    }

    static func marksMessage(media: String, update: LookaheadUpdate) -> [String: Any] {
        var message: [String: Any] = [
            "type": "marks",
            "media": media,
            "marks": update.marks.map { ["s": $0.start, "e": $0.end, "c": $0.category.rawValue, "w": $0.masked] },
            "scanned": update.scanned.ranges.map { [$0.lowerBound, $0.upperBound] },
            "received": update.received.ranges.map { [$0.lowerBound, $0.upperBound] },
        ]
        if let failure = update.failure { message["failure"] = failure }
        return message
    }

    /// A finite number from JSON, or nil.
    static func finite(_ value: Any?) -> Double? {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite else { return nil }
        return number
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    // MARK: Socket helpers

    static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw BridgeError("Socket path is too long: \(path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    /// Whether something is accepting connections on `path`.
    static func isServing(_ path: String) -> Bool {
        guard var address = try? address(for: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return result == 0
    }
}

public struct BridgeError: LocalizedError {
    public var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Connection

/// One browser (one native host process) on the socket.
final class Connection: @unchecked Sendable {
    let id: Int
    /// Set once, before the connection's messages are read.
    var browser: BrowserBridge.Browser?
    private let fd: Int32
    private let writes: DispatchQueue
    private let lock = NSLock()
    private var isClosed = false

    /// Chrome refuses messages from a host larger than 1 MB.
    static let maxOutgoing = 1_000_000

    init(id: Int, fd: Int32) {
        self.id = id
        self.fd = fd
        writes = DispatchQueue(label: "dev.tonedown.bridge.write.\(id)")
    }

    /// Blocks for the next message; nil when the connection is gone.
    func readMessage() -> [String: Any]? {
        while true {
            var header = [UInt8](repeating: 0, count: 4)
            guard readFully(&header) else { return nil }
            let length = Int(UInt32(header[0]) | UInt32(header[1]) << 8 | UInt32(header[2]) << 16 | UInt32(header[3]) << 24)
            guard length > 0, length < 64 << 20 else { return nil }
            var body = [UInt8](repeating: 0, count: length)
            guard readFully(&body) else { return nil }
            if let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] { return object }
        }
    }

    private func readFully(_ buffer: inout [UInt8]) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, $0.count - offset) }
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }

    func send(_ message: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return }
        guard body.count <= Self.maxOutgoing else {
            Log("bridge")
                .error("Dropped a \(body.count) byte message: browsers refuse more than 1 MB")
            return
        }
        var frame = Data(count: 4)
        let length = UInt32(body.count)
        frame[0] = UInt8(length & 0xFF)
        frame[1] = UInt8(length >> 8 & 0xFF)
        frame[2] = UInt8(length >> 16 & 0xFF)
        frame[3] = UInt8(length >> 24)
        frame.append(body)
        writes.async { [self, frame] in
            guard !lock.withLock({ isClosed }) else { return }
            frame.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n > 0 { offset += n; continue }
                    if n < 0 && errno == EINTR { continue }
                    return
                }
            }
        }
    }

    func close() {
        let wasOpen = lock.withLock {
            defer { isClosed = true }
            return !isClosed
        }
        guard wasOpen else { return }
        shutdown(fd, SHUT_RDWR)
        writes.async { Darwin.close(self.fd) }
    }
}
