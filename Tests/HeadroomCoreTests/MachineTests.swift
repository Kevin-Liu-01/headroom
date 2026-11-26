import Darwin
import Foundation
import Testing
@testable import HeadroomCore

@Suite("Open files, disk and the record that survives a full file table")
struct MachineTests {
    static let t0: Double = 1_800_000_000

    static func proc(_ pid: Int32, _ ppid: Int32, fds: Int?, pgid: Int32 = 0) -> Proc {
        Proc(pid: pid, ppid: ppid, name: "node", path: "/opt/homebrew/bin/node", footprint: 0, uid: 501, pgid: pgid, fds: fds)
    }

    static func machine(files: Int, max: Int = 491_520, disk: Double = 500, holders: [FileHolder] = []) -> MachineStats {
        MachineStats(openFiles: files, maxFiles: max, diskFreeGB: disk, diskTotalGB: 1858, holders: holders)
    }

    static func snap(_ seconds: Double, files: Int, holder: String) -> Snapshot {
        var s = Fixture.snapshot(claudeGB: 10)
        s.time = Date(timeIntervalSince1970: t0 + seconds)
        s.processCount = 900
        s.machine = machine(files: files, holders: [FileHolder(pid: 7, command: holder, fds: files / 2)])
        return s
    }

    // MARK: Holders

    @Test func theTopHoldersAreTheProcessesWithTheMostDescriptors() {
        let procs = [MachineTests.proc(1, 0, fds: nil)] + (2...9).map { MachineTests.proc(Int32($0), 1, fds: Int($0) * 100) }
            + [MachineTests.proc(10, 1, fds: 5000)]
        let top = MachineStats.topHolders(procs)
        #expect(top.map(\.pid) == [10, 9, 8, 7, 6])
        #expect(MachineStats.topHolders([MachineTests.proc(3, 1, fds: nil)]).isEmpty, "unreadable processes are never holders")
    }

    @Test func descriptorCountSeesFilesThisProcessOpens() throws {
        var lim = rlimit()
        getrlimit(RLIMIT_NOFILE, &lim)
        let want = rlim_t(6000)
        if lim.rlim_cur < want, lim.rlim_max >= want {
            var raised = lim
            raised.rlim_cur = want
            setrlimit(RLIMIT_NOFILE, &raised)
        }
        defer { setrlimit(RLIMIT_NOFILE, &lim) }
        var buffer: [proc_fdinfo] = []
        let before = try #require(SystemProbe.descriptorCount(getpid(), buffer: &buffer))
        var fds: [Int32] = []
        defer { fds.forEach { close($0) } }
        for _ in 0..<5000 {
            let fd = open("/dev/null", O_RDONLY)
            guard fd >= 0 else { break }
            fds.append(fd)
        }
        try #require(fds.count == 5000, "could not open 5,000 files in the test process")
        let after = try #require(SystemProbe.descriptorCount(getpid(), buffer: &buffer))
        // Other suites open and close files at the same time, so allow a little either way.
        #expect(abs(after - before - 5000) < 200, "the buffer grows past its first 4,096 entries: \(after - before)")
        #expect(SystemProbe.openFiles().max > 0)
        #expect(SystemProbe.disk().totalGB > 0)
    }

    // MARK: Job registry

    @Test func aJobOwnsItsProcessGroupAndItsDescendants() {
        let procs = [MachineTests.proc(100, 1, fds: 10, pgid: 100), MachineTests.proc(101, 100, fds: 10, pgid: 100),
                     MachineTests.proc(102, 101, fds: 10, pgid: 102), MachineTests.proc(200, 1, fds: 10, pgid: 200)]
        let byPid = Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) })
        let rows = [JobRegistry.Row(pid: 100, pgid: 100, purpose: "next dev", session: "4f2a91c0-aaaa")]
        #expect(JobRegistry.owner(of: 101, byPid: byPid, rows: rows)?.label == "next dev, session 4f2a91c0")
        #expect(JobRegistry.owner(of: 102, byPid: byPid, rows: rows) != nil, "a child that left the group still has the job as an ancestor")
        #expect(JobRegistry.owner(of: 200, byPid: byPid, rows: rows) == nil)
    }

    @Test func theRegistrySkipsFilesItCannotRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"pid":42,"pgid":42,"session_id":"s1","cwd":"/x","port":3000,"purpose":"vite","deadline":"2026-11-26T08:00:00Z"}"#.utf8)
            .write(to: dir.appendingPathComponent("a.json"))
        try Data("{half".utf8).write(to: dir.appendingPathComponent("b.json"))
        #expect(JobRegistry.read(dir: dir) == [JobRegistry.Row(pid: 42, pgid: 42, purpose: "vite", session: "s1")])
        #expect(JobRegistry.read(dir: dir.appendingPathComponent("missing")).isEmpty)
    }

    // MARK: Alerts

    @Test func openFilesNotifyAtTheLineAndRepeatWhileAbove() {
        var a = MachineAlerts()
        let t = Thresholds()
        let now = Date(timeIntervalSince1970: MachineTests.t0)
        #expect(a.step(MachineTests.machine(files: 290_000), t, now: now).isEmpty, "59 percent is under the line")
        let first = a.step(MachineTests.machine(files: 300_000, holders: [FileHolder(pid: 9, command: "node", fds: 20_490, cwd: "~/gt/cloud")]), t, now: now)
        #expect(first.map(\.kind) == [.files])
        #expect(first[0].title == "Open files at 61% of the limit")
        #expect(first[0].body.contains("node pid 9, 20,490 files, ~/gt/cloud"))
        #expect(a.step(MachineTests.machine(files: 300_000), t, now: now + 60).isEmpty)
        #expect(a.step(MachineTests.machine(files: 300_000), t, now: now + 300).first?.title.hasSuffix("(still)") == true)
        // Three samples under the line clear it, so the next crossing is a new one.
        for i in 1...3 { #expect(a.step(MachineTests.machine(files: 100_000), t, now: now + 300 + Double(i)).isEmpty) }
        #expect(a.step(MachineTests.machine(files: 300_000), t, now: now + 310).first?.title == "Open files at 61% of the limit")
    }

    @Test func lowDiskNotifiesOnceThenEverySixHours() {
        var a = MachineAlerts()
        let t = Thresholds()
        let now = Date(timeIntervalSince1970: MachineTests.t0)
        #expect(a.step(MachineTests.machine(files: 1, disk: 61), t, now: now).isEmpty)
        #expect(a.step(MachineTests.machine(files: 1, disk: 54), t, now: now).map(\.kind) == [.disk])
        #expect(a.step(MachineTests.machine(files: 1, disk: 53), t, now: now + 3600).isEmpty)
        #expect(a.step(MachineTests.machine(files: 1, disk: 53), t, now: now + 6 * 3600).first?.title == "53.0 GB of disk free (still)")
        #expect(a.step(nil, t, now: now).isEmpty, "a sample without machine numbers says nothing")
    }

    @Test func oldSettingsGetTheDefaultLines() throws {
        let t = try JSON.decoder().decode(Thresholds.self, from: Data(#"{"agentsWarningGB":50}"#.utf8))
        #expect(t.filesAlertPercent == 60 && t.diskAlertGB == 60)
        var odd = Thresholds()
        odd.filesAlertPercent = 400
        odd.diskAlertGB = -3
        #expect(odd.validated().filesAlertPercent == 100 && odd.validated().diskAlertGB == 0)
    }

    // MARK: Record

    @Test func aMinuteKeepsTheHoldersAtItsFilesPeak() throws {
        var m = Rollup(sample: MachineTests.snap(0, files: 100_000, holder: "small"), level: .ok)
        m.merge(Rollup(sample: MachineTests.snap(20, files: 300_000, holder: "big"), level: .ok))
        m.merge(Rollup(sample: MachineTests.snap(40, files: 200_000, holder: "mid"), level: .ok))
        #expect(m.files == Span(min: 100_000, avg: 200_000, max: 300_000))
        #expect(m.fileHolders?.map(\.command) == ["big"])
        #expect(m.procs == Span(900))
        #expect(m.maxFiles == 491_520)
        let back = try JSONDecoder().decode(Rollup.self, from: Track.lines([m]).dropLast())
        #expect(back.files == m.files && back.fileHolders == m.fileHolders && back.procs == m.procs && back.maxFiles == m.maxFiles)
    }

    @Test func recordsWrittenBefore2_3StillLoad() throws {
        let old = #"{"agents":[1,1,1],"claude":[1,1,1],"codex":[0,0,0],"compressed":0,"criticalMinutes":0,"free":[80,80,80],"level":"ok","minutes":1,"n":3,"peakT":1800000000,"processes":[],"seconds":60,"sessions":[],"swap":0,"t":1800000000,"total":128,"used":[20,20,20],"warningMinutes":0}"#
        let r = try JSONDecoder().decode(Rollup.self, from: Data(old.utf8))
        #expect(r.files == nil && r.fileHolders == nil)
        var merged = r
        merged.merge(Rollup(sample: MachineTests.snap(10, files: 5000, holder: "x"), level: .ok))
        #expect(merged.files == Span(5000) && merged.fileHolders?.first?.command == "x")
    }

    /// When the file table is full no file can be opened, so the recorder writes through the descriptors it opened
    /// at start. A file it can no longer open, here one made read-only, stands in for that.
    @Test func theRecorderWritesThroughTheFilesItKeepsOpen() throws {
        let paths = Fixture.tempPaths()
        defer { try? FileManager.default.removeItem(at: paths.dir) }
        let rec = Recorder(paths: paths, now: Date(timeIntervalSince1970: MachineTests.t0))
        let dayFile = paths.minutes(day: Track.day(MachineTests.t0))
        #expect(FileManager.default.fileExists(atPath: dayFile.path), "the day's file is opened at start")
        chmod(dayFile.path, 0o400)
        chmod(paths.hours.path, 0o400)
        #expect(open(dayFile.path, O_WRONLY | O_APPEND) < 0, "a new open fails")
        for s in stride(from: 0.0, through: 3700, by: 20) {
            rec.record(MachineTests.snap(s, files: 1000 + Int(s), holder: "h"), level: .ok)
        }
        let minutes = Track.minutes(paths: paths, from: MachineTests.t0, to: MachineTests.t0 + 3600)
        #expect(minutes.count == 60, "every minute of the hour reached the file")
        let last = try #require(minutes.last?.files)
        #expect(last.max == 4580, "\(last)")
        let hours = Track.decodeLines(try Data(contentsOf: paths.hours))
        #expect(hours.map(\.t) == [MachineTests.t0], "the hour reached hours.jsonl")
    }

    @Test func theNewestSampleComesFromStateOrTheRecord() throws {
        let paths = Fixture.tempPaths()
        defer { try? FileManager.default.removeItem(at: paths.dir) }
        let now = Date(timeIntervalSince1970: MachineTests.t0 + 3600)
        #expect(Track.lastSampleAge(paths: paths, now: now) == nil)
        // The app stopped 12 minutes ago: its last minute ended then.
        var m = Rollup(sample: MachineTests.snap(3600 - 13 * 60, files: 1, holder: "h"), level: .ok)
        m = m.finishedMinute()
        Track.append([m], to: paths.minutes(day: Track.day(m.t)), paths: paths)
        let age = try #require(Track.lastSampleAge(paths: paths, now: now))
        #expect(age == 12 * 60)
        #expect(age > Track.staleAfter)
        // A state.json written now makes it fresh.
        try Data("{}".utf8).write(to: paths.state)
        #expect((Track.lastSampleAge(paths: paths) ?? .infinity) < 5)
    }
}
