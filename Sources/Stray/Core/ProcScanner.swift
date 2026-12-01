import Darwin
import Foundation

/// A thin layer over libproc. Everything here works on processes of the current UID,
/// without sudo and without special privileges — a deliberate design decision:
/// no password prompts, no SMJobBless helper tool.
/// Agent processes are always user-owned, so we lose nothing by this.
enum ProcScanner {

    /// Processor time unit conversion — the only place in this program where a
    /// "CPU nanosecond" comes from.
    ///
    /// `pti_total_user` and `pti_total_system` are NOT in nanoseconds. They are in units of
    /// mach absolute time. On Intel one unit is exactly 1 ns, so the difference is not
    /// visible — on Apple Silicon it is 125/3 ns, i.e. ≈ 41.67 ns.
    ///
    /// Treating them as nanoseconds understated EVERY CPU reading by a factor of 41.67. Measured:
    /// a process burning 100% of a core (`ps` showed 98.3%) reported 2.4% here. The consequences
    /// reached much further than a single column in the UI:
    ///
    ///   · D1 (Spinner) has a 70% threshold and requires ONE thread, i.e. at most 100%
    ///     of real CPU. Divided by 41.67, the maximum came out at 2.4%.
    ///     The detector could never have fired even once on any M-series Mac.
    ///   · The candidate filter (15% threshold) screened out everything that burns CPU,
    ///     so the right processes never reached the detectors at all.
    ///   · "CPU time today/this week" in the footprint ledger was understated by a factor of 41.67.
    ///   · The own cost in the footer — the one the program flaunts as proof of
    ///     honesty — was too.
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        // Guard against division by zero, in case the call fails.
        guard info.denom != 0, info.numer != 0 else { return (1, 1) }
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    static func machToNanos(_ ticks: UInt64) -> UInt64 {
        ticks / timebase.denom &* timebase.numer
            &+ (ticks % timebase.denom) &* timebase.numer / timebase.denom
    }

    // Constants from libproc.h — they are not imported into Swift as symbols.
    private static let PROC_ALL_PIDS: UInt32 = 1
    private static let PROC_PIDTASKALLINFO: Int32 = 2
    private static let RUSAGE_INFO_V4: Int32 = 4

    /// Measured: 1048 processes → ~2.3 ms per full sample (0.078% CPU with a 3 s window).
    static func listPIDs() -> [Int32] {
        let needed = proc_listpids(PROC_ALL_PIDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        // headroom for processes spawned between the two calls
        let capacity = Int(needed) / MemoryLayout<Int32>.size + 64
        var buffer = [Int32](repeating: 0, count: capacity)
        let got = proc_listpids(PROC_ALL_PIDS, 0, &buffer,
                                Int32(capacity * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        let count = Int(got) / MemoryLayout<Int32>.size
        return buffer[0..<count].filter { $0 > 0 }
    }

    private static func taskAllInfo(_ pid: Int32) -> proc_taskallinfo? {
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        let rc = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, $0, size)
        }
        return rc == size ? info : nil
    }

    private static func rusage(_ pid: Int32) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return rc == 0 ? info : nil
    }

    /// Two syscalls per process. Returns nil for other users'/root processes — that is normal,
    /// ~27% of the processes on the system are unreadable and we skip them on purpose.
    static func sample(_ pid: Int32, at now: Date) -> (ProcMetrics, uid_t, String, Int32, Date)? {
        guard let t = taskAllInfo(pid) else { return nil }
        let ru = rusage(pid)

        let name = withUnsafePointer(to: t.pbsd.pbi_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) }
        }
        let comm = withUnsafePointer(to: t.pbsd.pbi_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
        }

        let metrics = ProcMetrics(
            at: now,
            ppid: Int32(bitPattern: t.pbsd.pbi_ppid),
            threads: t.ptinfo.pti_threadnum,
            cpuNanos: machToNanos(UInt64(bitPattern: Int64(t.ptinfo.pti_total_user))
                                &+ UInt64(bitPattern: Int64(t.ptinfo.pti_total_system))),
            rss: UInt64(bitPattern: Int64(t.ptinfo.pti_resident_size)),
            diskRead: ru?.ri_diskio_bytesread ?? 0,
            diskWritten: ru?.ri_diskio_byteswritten ?? 0,
            wakeups: (ru?.ri_interrupt_wkups ?? 0) &+ (ru?.ri_pkg_idle_wkups ?? 0),
            contextSwitches: t.ptinfo.pti_csw
        )

        let started = Date(timeIntervalSince1970:
            Double(t.pbsd.pbi_start_tvsec) + Double(t.pbsd.pbi_start_tvusec) / 1_000_000)

        return (metrics, t.pbsd.pbi_uid, name.isEmpty ? comm : name,
                Int32(bitPattern: t.pbsd.pbi_ppid), started)
    }

    /// The controlling terminal of a process — the same as the TTY column in `ps`.
    ///
    /// `nil` means "none" (`ps` prints `??` then). This is the mechanism behind the whole
    /// orphan phenomenon: an agent runs commands through pipes, because it has to capture stdout,
    /// so the child never gets a PTY. Without a controlling terminal there is no SIGHUP when the
    /// window is closed, and without SIGHUP nothing ever tells the process to die.
    ///
    /// PPID == 1 alone only says that the parent died. The missing terminal says WHY nobody
    /// cleaned it up afterwards — and it is an independent, cheap confirmation of the diagnosis.
    static func controllingTTY(_ pid: Int32) -> String? {
        let PROC_PIDTBSDINFO: Int32 = 3
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard rc == size, info.e_tdev != 0xFFFF_FFFF else { return nil }   // NODEV
        return String(format: "ttys%03d", info.e_tdev & 0xFF_FFFF)
    }

    /// The agent's trace, read from the process's ENVIRONMENT VARIABLES.
    ///
    /// This is a measurement, not a guess based on the binary's name. The environment is inherited via
    /// `fork`/`exec`, so a descendant carries these markers for its whole life — even when the
    /// parent died long ago and `ppid` is 1. That makes it possible to assign a session even to
    /// processes that were orphaned before Stray ever started.
    struct AgentEnv: Sendable {
        let vendor: String        // "claude", "codex", "cursor", "aider"
        let sessionID: String?    // stable session identifier
        let agentPID: Int32?      // PID of the session that launched this process
        let entrypoint: String?   // "cli", "vscode", …
    }

    /// Keys whose values we are allowed to read. Everything outside this list is
    /// discarded before it leaves the parsing function.
    ///
    /// This is not overzealousness: right next to the markers sits `CLAUDE_CODE_MESSAGING_TOKEN`,
    /// a live secret. Reading someone else's environment means walking past
    /// passwords, API keys and tokens — so we take only what is named, and never
    /// retain the rest for even a moment longer than the loop lasts.
    private static let allowedEnvKeys: Set<String> = [
        "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_PID", "CLAUDE_CODE_ENTRYPOINT",
        "CODEX_SESSION_ID", "CODEX_PID", "CODEX_ENTRYPOINT",
        "CURSOR_SESSION_ID", "CURSOR_TRACE_ID",
        "AIDER_SESSION_ID", "GEMINI_CLI_SESSION_ID",
    ]

    /// An additional safeguard in case the list above ever grows carelessly.
    private static func isSecretKey(_ key: String) -> Bool {
        let k = key.uppercased()
        return k.contains("TOKEN") || k.contains("SECRET") || k.contains("PASSWORD")
            || k.contains("KEY") || k.contains("AUTH") || k.contains("CREDENTIAL")
    }

    /// The full command line via KERN_PROCARGS2.
    /// More expensive than proc_pidinfo, so called ONLY once, when a process is first seen.
    ///
    /// Buffer layout: [int32 argc][exec_path\0][\0 padding][argv0\0][argv1\0]...[envp]
    /// One `sysctl` yields both the arguments and the environment — so we read both at once.
    /// Called only once per process, when it is first seen.
    static func processInfo(_ pid: Int32) -> (command: String?, agent: AgentEnv?) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return (nil, nil)
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return (nil, nil) }

        var argc: Int32 = 0
        memcpy(&argc, buffer, MemoryLayout<Int32>.size)
        guard argc > 0 else { return (nil, nil) }

        var i = MemoryLayout<Int32>.size
        while i < size && buffer[i] != 0 { i += 1 }   // skip exec_path
        while i < size && buffer[i] == 0 { i += 1 }   // skip padding

        var args: [String] = []
        var env: [String: String] = [:]
        var current = [CChar]()
        var seen: Int32 = 0

        // First bytes of the names of all the variables we care about: C (CLAUDE/CODEX/CURSOR),
        // A (AIDER), G (GEMINI). Checking a single byte filters out ~95% of the environment
        // BEFORE any String is created — and it was the allocations that cost,
        // not the read itself: they made the tick median jump from ~4 to ~9 ms.
        let interestingFirstBytes: Set<CChar> = [67, 65, 71]   // 'C', 'A', 'G'

        while i < size {
            if buffer[i] == 0 {
                let isEnv = seen >= argc
                if isEnv, let first = current.first, !interestingFirstBytes.contains(first) {
                    current.removeAll(keepingCapacity: true)
                    i += 1
                    continue
                }
                current.append(0)
                let piece = String(cString: current)
                current.removeAll(keepingCapacity: true)
                if seen < argc {
                    args.append(piece)
                    seen += 1
                } else if let eq = piece.firstIndex(of: "=") {
                    let key = String(piece[piece.startIndex..<eq])
                    // We take the value ONLY for named keys. The rest — including
                    // tokens lying right next to them — is discarded immediately.
                    if allowedEnvKeys.contains(key), !isSecretKey(key) {
                        env[key] = String(piece[piece.index(after: eq)...])
                    }
                }
            } else {
                current.append(buffer[i])
            }
            i += 1
        }

        let command = args.joined(separator: " ")
        return (command.isEmpty ? nil : command, agentEnv(from: env))
    }

    private static func agentEnv(from env: [String: String]) -> AgentEnv? {
        if env["CLAUDECODE"] != nil || env["CLAUDE_CODE_SESSION_ID"] != nil {
            return AgentEnv(vendor: "claude",
                            sessionID: env["CLAUDE_CODE_SESSION_ID"],
                            agentPID: env["CLAUDE_PID"].flatMap(Int32.init),
                            entrypoint: env["CLAUDE_CODE_ENTRYPOINT"])
        }
        if env["CODEX_SESSION_ID"] != nil {
            return AgentEnv(vendor: "codex", sessionID: env["CODEX_SESSION_ID"],
                            agentPID: env["CODEX_PID"].flatMap(Int32.init),
                            entrypoint: env["CODEX_ENTRYPOINT"])
        }
        if let id = env["CURSOR_SESSION_ID"] ?? env["CURSOR_TRACE_ID"] {
            return AgentEnv(vendor: "cursor", sessionID: id, agentPID: nil, entrypoint: nil)
        }
        if let id = env["AIDER_SESSION_ID"] {
            return AgentEnv(vendor: "aider", sessionID: id, agentPID: nil, entrypoint: nil)
        }
        if let id = env["GEMINI_CLI_SESSION_ID"] {
            return AgentEnv(vendor: "gemini", sessionID: id, agentPID: nil, entrypoint: nil)
        }
        return nil
    }

    /// Backward compatibility for call sites that need only the command line.
    static func commandLine(_ pid: Int32) -> String? { processInfo(pid).command }

    /// Whether the process listens on a TCP port and how many established connections it has.
    ///
    /// This settles the hardest question in the product: an orphan that is "in use" versus a dead one.
    /// Metro with a simulator attached has connections. A forgotten `next dev` has none.
    static func socketState(_ pid: Int32) -> (listeningPorts: [Int], established: Int) {
        let PROC_PIDLISTFDS: Int32 = 1
        let PROC_PIDFDSOCKETINFO: Int32 = 3
        let PROX_FDTYPE_SOCKET: UInt32 = 2

        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufSize > 0 else { return ([], 0) }
        let count = Int(bufSize) / MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds,
                               Int32(fds.count * MemoryLayout<proc_fdinfo>.size))
        guard got > 0 else { return ([], 0) }

        var ports: [Int] = []
        var established = 0
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size)
        where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var si = socket_fdinfo()
            let sz = Int32(MemoryLayout<socket_fdinfo>.size)
            let rc = withUnsafeMutablePointer(to: &si) {
                proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, $0, sz)
            }
            guard rc == sz, si.psi.soi_family == AF_INET || si.psi.soi_family == AF_INET6 else {
                continue
            }
            // TSI_S_LISTEN == 1, TSI_S_ESTABLISHED == 4 (netinet/tcp_fsm.h)
            let tcp = si.psi.soi_proto.pri_tcp
            switch tcp.tcpsi_state {
            case 1:
                let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded:
                    tcp.tcpsi_ini.insi_lport)))
                if port > 0 { ports.append(port) }
            case 4:
                established += 1
            default:
                break
            }
        }
        return (Array(Set(ports)).sorted(), established)
    }
}
