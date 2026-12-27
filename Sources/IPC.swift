import Darwin
import Foundation

// MARK: - Locks

/// Advisory lock held until the process exits or `close`. Polls briefly instead of blocking forever.
func lock(_ path: String, wait: Double) -> Int32? {
    Paths.prepare()
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return nil }
    let deadline = Date().addingTimeInterval(wait)
    var pause: UInt32 = 5_000
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        if Date() >= deadline { close(fd); return nil }
        usleep(pause)
        pause = min(pause * 2, 80_000)
    }
    return fd
}

// MARK: - Control socket

private func withAddress<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R? {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    let path = Array(Paths.socket.utf8)
    guard path.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path) }
    return withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

private func newSocket() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    setNoSigpipe(fd)
    return fd
}

private func setNoSigpipe(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

private func setTimeout(_ fd: Int32, _ seconds: Double) {
    var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1e6))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

typealias Message = [String: Any]

/// Sends one request to the running app. nil means no app answered.
func request(_ m: Message, timeout: Double = 2) -> String? {
    let fd = newSocket()
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    setTimeout(fd, timeout)
    guard withAddress({ connect(fd, $0, $1) }) == 0, let d = try? JSONSerialization.data(withJSONObject: m) else { return nil }
    guard d.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == d.count else { return nil }
    shutdown(fd, SHUT_WR)
    let reply = String(decoding: readAll(fd), as: UTF8.self)
    return reply.isEmpty ? nil : reply
}

/// Listening side, driven by the main run loop.
final class ControlSocket {
    private var cf: CFFileDescriptor?
    fileprivate let handler: (Message) -> String?
    init(_ handler: @escaping (Message) -> String?) { self.handler = handler }

    func open() -> Bool {
        if request(["cmd": "ping"], timeout: 0.5) != nil { return false }  // a live instance owns it
        unlink(Paths.socket)
        let fd = newSocket()
        guard fd >= 0, withAddress({ bind(fd, $0, $1) }) == 0, chmod(Paths.socket, 0o600) == 0, listen(fd, 16) == 0 else { return false }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        // CFFileDescriptor rather than CFSocket, which starts a thread of its own.
        var ctx = CFFileDescriptorContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        cf = CFFileDescriptorCreate(nil, fd, true, { cf, _, info in
            guard let info else { return }
            let me = Unmanaged<ControlSocket>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated {
                while me.cf != nil, case let client = accept(CFFileDescriptorGetNativeDescriptor(cf), nil, nil), client >= 0 { me.serve(client) }
                if me.cf != nil { CFFileDescriptorEnableCallBacks(cf, kCFFileDescriptorReadCallBack) }
            }
        }, &ctx)
        CFRunLoopAddSource(CFRunLoopGetMain(), CFFileDescriptorCreateRunLoopSource(nil, cf, 0), .commonModes)
        CFFileDescriptorEnableCallBacks(cf, kCFFileDescriptorReadCallBack)
        return true
    }

    func shut() {
        guard let s = cf else { return }
        unlink(Paths.socket)
        cf = nil
        CFFileDescriptorInvalidate(s)
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, 0)  // accepted sockets inherit O_NONBLOCK
        setNoSigpipe(fd)
        setTimeout(fd, 0.5)
        guard let m = try? JSONSerialization.jsonObject(with: readAll(fd, limit: 65536)) as? Message, let r = handler(m) else { return }
        _ = Array(r.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}

// MARK: - Process exits and signals

final class Events {
    private let kq = kqueue()
    private var exits: [pid_t: [() -> Void]] = [:]
    var onSignal: () -> Void = {}

    init() {
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
        var ctx = CFFileDescriptorContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cf = CFFileDescriptorCreate(nil, kq, false, { cf, _, info in
            guard let info else { return }
            let me = Unmanaged<Events>.fromOpaque(info).takeUnretainedValue()
            CFFileDescriptorEnableCallBacks(cf, kCFFileDescriptorReadCallBack)
            MainActor.assumeIsolated { me.drain() }
        }, &ctx)
        CFRunLoopAddSource(CFRunLoopGetMain(), CFFileDescriptorCreateRunLoopSource(nil, cf, 0), .commonModes)
        CFFileDescriptorEnableCallBacks(cf, kCFFileDescriptorReadCallBack)
        signal(SIGHUP, SIG_IGN)
        for s in [SIGINT, SIGTERM] { signal(s, SIG_IGN); _ = add(UInt(s), EVFILT_SIGNAL, 0) }
    }

    private func add(_ ident: UInt, _ filter: Int32, _ fflags: UInt32) -> Bool {
        var e = kevent(ident: ident, filter: Int16(filter), flags: UInt16(EV_ADD | EV_CLEAR), fflags: fflags, data: 0, udata: nil)
        return kevent(kq, &e, 1, nil, 0, nil) == 0
    }

    /// Runs `body` once when the process exits. Returns false if it is already gone.
    func onExit(_ pid: pid_t, _ body: @escaping () -> Void) -> Bool {
        guard exits[pid] != nil || add(UInt(pid), EVFILT_PROC, NOTE_EXIT) else { return false }
        exits[pid, default: []].append(body)
        return true
    }

    private func drain() {
        var e = kevent()
        var zero = timespec()
        while kevent(kq, nil, 0, &e, 1, &zero) == 1 {
            if e.filter == Int16(EVFILT_SIGNAL) { onSignal() } else {
                exits.removeValue(forKey: pid_t(e.ident))?.forEach { $0() }
            }
        }
    }

    /// Runs a command without blocking the run loop, for the administrator dialog.
    @discardableResult
    func runAsync(_ argv: [String], _ done: @escaping (Int32, String) -> Void) -> pid_t {
        let p = spawn(argv, .capture)
        guard p.pid > 0 else { done(127, ""); return 0 }
        let finish = {
            let out = String(decoding: readAll(p.output), as: UTF8.self)
            close(p.output)
            done(reap(p.pid), out)
        }
        if !onExit(p.pid, finish) { finish() }
        return p.pid
    }
}
