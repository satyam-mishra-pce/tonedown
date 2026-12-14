import Foundation

// Native messaging host for ToneDown's browser extension.
//
// The browser starts this process when the extension connects, and talks to it
// over stdin and stdout with native messaging framing (a 32-bit length in
// native byte order, then JSON). It relays those bytes unchanged to the ToneDown
// app's Unix socket and back, so all the work happens in the app. If ToneDown
// isn't running, it answers with one "unavailable" message and exits.

let socketPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("ToneDown/bridge.sock").path

func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let n = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
        if n > 0 { offset += n; continue }
        if n < 0 && errno == EINTR { continue }
        return false
    }
    return true
}

func reply(_ object: [String: Any]) {
    guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
    var length = UInt32(body.count)
    var frame = Data(bytes: &length, count: 4)
    frame.append(body)
    _ = frame.withUnsafeBytes { writeAll(STDOUT_FILENO, $0) }
}

/// Copies bytes from one descriptor to another until either side closes.
func pump(from source: Int32, to destination: Int32) {
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress!, $0.count) }
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { return }
        let ok = buffer.withUnsafeBytes { writeAll(destination, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        guard ok else { return }
    }
}

signal(SIGPIPE, SIG_IGN)

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8)
guard fd >= 0, pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
    reply(["type": "unavailable", "reason": "ToneDown's socket path can't be used."])
    exit(0)
}
withUnsafeMutableBytes(of: &address.sun_path) { raw in
    raw.copyBytes(from: pathBytes)
    raw[pathBytes.count] = 0
}
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard connected == 0 else {
    reply(["type": "unavailable", "reason": "ToneDown isn't running."])
    exit(0)
}

// Browser to app on a second thread; app to browser here. Either side closing ends the relay.
let upstream = Thread {
    pump(from: STDIN_FILENO, to: fd)
    shutdown(fd, SHUT_RDWR)
}
upstream.start()
pump(from: fd, to: STDOUT_FILENO)
exit(0)
