import Darwin
import Foundation

/// Another version of DeskLink, started to help this one. Its file could be replaced after
/// having been checked, so it is started stopped, and goes on only if the process itself is
/// DeskLink. Another program of this user could let it run earlier; that gains nothing,
/// because the process never acts with the permissions of this app.
/// The methods block.
final class GenuineProcess {
    private let process: pid_t
    private let input: FileHandle, output: FileHandle
    private let lock = NSLock()
    private var ended = false

    init?(_ executable: URL, _ arguments: [String], signedBy requirement: String) {
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return nil }
        guard pipe(&fromChild) == 0 else { toChild.forEach { close($0) }; return nil }
        // No other process may hold these ends, or the closing of one would go unnoticed.
        for end in toChild + fromChild { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?, signals = sigset_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        // Threads which run queues block signals, and a child would inherit that.
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)
        // Its own session: macOS ends the process group of an app together with it.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        // macOS otherwise counts a child as part of the app which started it, with its access to
        // the screen and the input. Not in the public headers; used since macOS 10.14.
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        if let function = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") {
            _ = unsafeBitCast(function, to: Disclaim.self)(&attributes, 1)
        }

        var child: pid_t = 0
        var words: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        let started = posix_spawn(&child, executable.path, &actions, &attributes, &words, environ) == 0
        close(toChild[0]); close(fromChild[1])
        input = FileHandle(fileDescriptor: toChild[1], closeOnDealloc: true)
        output = FileHandle(fileDescriptor: fromChild[0], closeOnDealloc: true)
        process = child
        guard started else { return nil }
        guard UpdatePackage.isGenuine(child: child, signedBy: requirement) else {
            DeskLinkLogger.shared.warning("Update: another program took the place of the new version. It was not run.")
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
            return nil
        }
        kill(child, SIGCONT)
    }

    func send(_ order: UpdateOrder) -> Bool {
        guard var line = try? JSONEncoder().encode(order) else { return false }
        line.append(0x0A)
        return (try? input.write(contentsOf: line)) != nil
    }

    /// Nil as well when the process ends, or is ended for taking too long.
    func answer(within seconds: TimeInterval) -> UpdateAnswer? {
        let late = DispatchWorkItem { self.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: late)
        defer { late.cancel() }
        var line = Data()
        while let byte = try? output.read(upToCount: 1), let value = byte.first {
            if value == 0x0A { return UpdateAnswer(rawValue: String(decoding: line, as: UTF8.self)) }
            line.append(value)
            if line.count > 64 { break }
        }
        return nil
    }

    /// Once, at the end. True if the process says that it did its work.
    @discardableResult
    func finish(within seconds: TimeInterval) -> Bool {
        try? input.close()
        let limit = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            if let status = result() { return status == 0 }
            if ProcessInfo.processInfo.systemUptime > limit { stop() }
            usleep(50_000)
        }
    }

    private func result() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        var status: Int32 = 0
        guard !ended, waitpid(process, &status, WNOHANG) == 0 else { ended = true; return status }
        return nil
    }

    /// Once waited for, the number may belong to another process.
    private func stop() {
        lock.lock()
        if !ended { kill(process, SIGKILL) }
        lock.unlock()
    }
}
