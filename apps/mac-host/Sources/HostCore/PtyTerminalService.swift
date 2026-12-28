import Darwin
import Foundation

/// Native macOS PTY shell service powering Mote's mobile "Terminal" tab.
/// Spawns the user's real login shell (`/bin/zsh -l`) inside a real POSIX PTY (`forkpty`)
/// so interactive tools, Coding Agents, git, ssh, and colors stream natively at <5ms latency.
public final class PtyTerminalService: @unchecked Sendable {
    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "mote.pty.io", qos: .userInteractive)
    private let onOutput: @Sendable (Data, Bool, Int32) -> Void

    public init(onOutput: @escaping @Sendable (Data, Bool, Int32) -> Void) {
        self.onOutput = onOutput
    }

    deinit {
        stop()
    }

    public func start(cols: UInt16 = 60, rows: UInt16 = 32, cwd: String = "") {
        stop()

        var ws = winsize(ws_row: max(10, rows), ws_col: max(20, cols), ws_xpixel: 0, ws_ypixel: 0)
        var fd: Int32 = -1
        let pid = forkpty(&fd, nil, nil, &ws)

        if pid == 0 {
            // Child process inside real PTY
            let targetDir = cwd.isEmpty ? NSHomeDirectory() : cwd
            _ = chdir(targetDir)
            setenv("TERM", "xterm-256color", 1)
            setenv("LANG", "en_US.UTF-8", 1)
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup(shell), strdup("-l"), nil]
            execv(shell, argv)
            _exit(127)
        }

        guard pid > 0, fd >= 0 else { return }

        // Non-blocking reads on master PTY fd
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        lock.lock()
        self.masterFD = fd
        self.childPID = pid
        lock.unlock()

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                self.onOutput(Data(buf[0..<n]), false, 0)
            } else if n == 0 {
                var status: Int32 = 0
                waitpid(pid, &status, WNOHANG)
                self.onOutput(Data(), true, status)
                self.stop()
            }
        }
        src.setCancelHandler {
            close(fd)
        }
        lock.lock()
        self.readSource = src
        lock.unlock()
        src.resume()
    }

    public func writeInput(_ data: Data) {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            _ = Darwin.write(fd, ptr, raw.count)
        }
    }

    public func resize(cols: UInt16, rows: UInt16) {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0 else { return }
        var ws = winsize(ws_row: max(10, rows), ws_col: max(20, cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    public func stop() {
        lock.lock()
        let src = readSource
        let pid = childPID
        readSource = nil
        masterFD = -1
        childPID = -1
        lock.unlock()

        src?.cancel()
        if pid > 0 {
            kill(pid, SIGHUP)
            var status: Int32 = 0
            waitpid(pid, &status, WNOHANG)
        }
    }
}
