import Foundation

// The machine beside memory: the system's open files against kern.maxfiles, the processes holding the most of them,
// and free disk. On 2026-11-26 the file table filled from about 05:20Z and the Mac rebooted at 05:34Z, and nothing had
// recorded who held the files. Headroom records it and notifies; it never stops or holds back anything because of it.

/// A process among those holding the most open files.
public struct FileHolder: Codable, Equatable, Sendable {
    public var pid: Int32
    /// The program and its first arguments, shortened.
    public var command: String
    public var fds: Int
    /// The working directory, with the home folder written as ~.
    public var cwd: String?
    /// The job that started it, from the job registry in ~/.local/state/agent-jobs, when one did.
    public var owner: String?

    public init(pid: Int32, command: String, fds: Int, cwd: String? = nil, owner: String? = nil) {
        self.pid = pid
        self.command = command
        self.fds = fds
        self.cwd = cwd
        self.owner = owner
    }
}

/// The machine at one sample.
public struct MachineStats: Codable, Equatable, Sendable {
    /// kern.num_files and kern.maxfiles.
    public var openFiles: Int
    public var maxFiles: Int
    /// Free and total space of the data volume, in GB of 2^30 bytes, as `df -h` shows them.
    public var diskFreeGB: Double
    public var diskTotalGB: Double
    /// The processes holding the most descriptors, most first. Only the person's own processes can be read.
    public var holders: [FileHolder]

    public init(openFiles: Int, maxFiles: Int, diskFreeGB: Double, diskTotalGB: Double, holders: [FileHolder] = []) {
        self.openFiles = openFiles
        self.maxFiles = maxFiles
        self.diskFreeGB = diskFreeGB
        self.diskTotalGB = diskTotalGB
        self.holders = holders
    }

    /// Open files as a percentage of the limit, or 0 when the limit is unknown.
    public var filesPercent: Double {
        maxFiles > 0 ? 100 * Double(openFiles) / Double(maxFiles) : 0
    }

    public static let holderCount = 5

    /// The processes with the most open descriptors, most first.
    public static func topHolders(_ procs: [Proc], limit: Int = holderCount) -> [Proc] {
        Array(procs.filter { ($0.fds ?? 0) > 0 }.sorted { ($0.fds!, $1.pid) > ($1.fds!, $0.pid) }.prefix(limit))
    }

    /// "312,400" with grouping, for the alerts and the CLI.
    public static func count(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// "node pid 4120, 20,490 files, ~/gt/cloud (job next dev)".
    public static func describe(_ h: FileHolder) -> String {
        var s = "\(h.command) pid \(h.pid), \(count(h.fds)) files"
        if let cwd = h.cwd { s += ", \(cwd)" }
        if let owner = h.owner { s += " (job \(owner))" }
        return s
    }
}

/// The job registry that the `job` launcher writes: one JSON file per job in ~/.local/state/agent-jobs, holding
/// at least {pid, pgid, session_id, cwd, port, purpose, deadline}. Headroom only reads it, to name the job behind a
/// process, and reads nothing when the folder does not exist yet.
public enum JobRegistry {
    public struct Row: Equatable, Sendable {
        public var pid: Int32?
        public var pgid: Int32?
        public var purpose: String?
        public var session: String?

        public init(pid: Int32? = nil, pgid: Int32? = nil, purpose: String? = nil, session: String? = nil) {
            self.pid = pid
            self.pgid = pgid
            self.purpose = purpose
            self.session = session
        }

        /// "next dev, session 4f2a91c0".
        public var label: String {
            let what = purpose ?? pid.map { "pid \($0)" } ?? "job"
            guard let session, !session.isEmpty else { return what }
            return "\(what), session \(session.prefix(8))"
        }
    }

    public static var defaultDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/agent-jobs", isDirectory: true)
    }

    /// The rows in the folder. A file that cannot be read or parsed is skipped, so a full file table or a half
    /// written row never stops a sample.
    public static func read(dir: URL = defaultDir) -> [Row] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            func int(_ k: String) -> Int32? { (o[k] as? NSNumber).map { Int32(truncatingIfNeeded: $0.intValue) } }
            let purpose = (o["purpose"] as? String) ?? (o["name"] as? String)
            return Row(pid: int("pid"), pgid: int("pgid"), purpose: purpose, session: o["session_id"] as? String)
        }
    }

    /// The job that owns a process: a row whose pid is the process or one of its ancestors, or whose process group
    /// is that of the process or of one of its ancestors.
    public static func owner(of pid: Int32, byPid: [Int32: Proc], rows: [Row]) -> Row? {
        guard !rows.isEmpty else { return nil }
        var cur = byPid[pid]
        var steps = 0
        while let p = cur, p.pid > 1, steps < 64 {
            if let r = rows.first(where: { $0.pid == p.pid || ($0.pgid != nil && $0.pgid! > 1 && $0.pgid == p.pgid) }) { return r }
            cur = byPid[p.ppid]
            steps += 1
        }
        return nil
    }
}

/// Decides when to notify about open files and disk space. Pure, like AlertEngine. Each line notifies when it is
/// crossed, then again every `repeatMinutes` for files, which fill in minutes, and every 6 hours for disk, which
/// fills in days. A line counts as cleared after three samples back on the safe side.
public struct MachineAlerts: Sendable {
    public static let diskRepeat: TimeInterval = 6 * 3600
    public var settleSamples = 3

    private var filesAt: Date?
    private var filesClear = 0
    private var diskAt: Date?
    private var diskClear = 0

    public init() {}

    public mutating func step(_ m: MachineStats?, _ t: Thresholds, now: Date) -> [AlertEngine.Alert] {
        guard let m else { return [] }
        var out: [AlertEngine.Alert] = []
        if m.maxFiles > 0, m.filesPercent >= t.filesAlertPercent {
            filesClear = 0
            if filesAt == nil || now.timeIntervalSince(filesAt!) >= t.repeatMinutes * 60 {
                let still = filesAt != nil
                filesAt = now
                var body = "\(MachineStats.count(m.openFiles)) of \(MachineStats.count(m.maxFiles)) files are open. At the limit nothing on the Mac can open a file."
                if !m.holders.isEmpty {
                    body += " Most held by: " + m.holders.prefix(3).map(MachineStats.describe).joined(separator: "; ") + "."
                }
                out.append(AlertEngine.Alert(kind: .files, level: .warning,
                                             title: "Open files at \(Int(m.filesPercent))% of the limit" + (still ? " (still)" : ""),
                                             body: body))
            }
        } else if filesAt != nil {
            filesClear += 1
            if filesClear >= settleSamples { filesAt = nil; filesClear = 0 }
        }
        if m.diskTotalGB > 0, m.diskFreeGB < t.diskAlertGB {
            diskClear = 0
            if diskAt == nil || now.timeIntervalSince(diskAt!) >= MachineAlerts.diskRepeat {
                let still = diskAt != nil
                diskAt = now
                out.append(AlertEngine.Alert(kind: .disk, level: .warning,
                                             title: "\(Format.gb(m.diskFreeGB)) of disk free" + (still ? " (still)" : ""),
                                             body: "The data volume has \(Format.gb(m.diskFreeGB)) of \(Format.gb(m.diskTotalGB)) free, under the \(Format.gb(t.diskAlertGB)) line."))
            }
        } else if diskAt != nil {
            diskClear += 1
            if diskClear >= settleSamples { diskAt = nil; diskClear = 0 }
        }
        return out
    }
}
