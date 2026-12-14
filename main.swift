// Watched Pot: a watched pot never boils. How much of your day goes to watching an AI coding agent run?
// Every 15 seconds it asks two questions: is a Claude Code or Codex turn in progress
// (read from their own session logs), and are you using the keyboard or mouse?
// Each sample lands in one bucket: Watching the agent, Waiting on you, Working alongside, Working solo or Away.
// Agents run, you work. Nothing leaves your Mac: no network, no accounts, no tracking.

import AppKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement

let appName = "Watched Pot"

// MARK: - The rule (README.md quotes these numbers)

enum Rule {
    static let tick: Double = 15             // seconds between samples
    static let active: Double = 60           // keyboard or mouse in the last minute: you're doing something
    static let awayAfter: Double = 5 * 60    // no input for 5 minutes: away, counted from your last input
    static let quietTurn: Double = 5 * 60    // a running turn whose log goes quiet for 5 minutes stops counting
    static let commandPrompt: Double = 5     // a shell command that hasn't started 5 s after the call is waiting for approval
    static let quickToolPrompt: Double = 15  // a file read or edit still pending after 15 s is waiting for approval
    static let longestWait: Double = 30 * 60 // a prompt left unanswered for 30 minutes stops counting
    static let dayStartHour = 5              // a day runs 5 AM to 5 AM, so a late night counts toward the day it started
}

enum Bucket: String, CaseIterable {
    case watching, waiting, alongside, solo, away
    var title: String {
        switch self {
        case .watching: return "Watching the agent"
        case .waiting: return "Waiting on you"
        case .alongside: return "Working alongside"
        case .solo: return "Working solo"
        case .away: return "Away"
        }
    }
    var color: NSColor {
        switch self {
        case .watching: return .systemOrange
        case .waiting: return .systemPurple
        case .alongside: return .systemBlue
        case .solo: return .systemGreen
        case .away: return .tertiaryLabelColor
        }
    }
}

/// Every sample goes to exactly one bucket.
func classify(locked: Bool, idle: Double, agentRunning: Bool, agentWaiting: Bool, inAgentApp: Bool) -> Bucket {
    if locked || idle >= Rule.awayAfter { return .away }
    if agentWaiting { return .waiting }   // an agent has stopped to ask you something
    if !agentRunning { return .solo }
    if idle < Rule.active && !inAgentApp { return .alongside }
    return .watching   // an agent is running and you're idle, or you're in the app it runs in
}

// MARK: - Processes: which app an agent runs in, and whether its tool call has started a command

struct Processes {
    struct Proc { let ppid: pid_t; let name: String; let started: Date }
    var all: [pid_t: Proc] = [:]

    static func snapshot() -> Processes {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return Processes() }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = list.count * stride
        guard sysctl(&mib, 4, &list, &size, nil, 0) == 0 else { return Processes() }
        var out = Processes()
        for p in list.prefix(size / stride) {
            let name = withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let t = p.kp_proc.p_un.__p_starttime
            out.all[p.kp_proc.p_pid] = Proc(ppid: p.kp_eproc.e_ppid, name: name,
                                            started: Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6))
        }
        return out
    }

    /// Claude Code processes. Its installer names the binary after the version (…/claude/versions/2.1.3).
    var claude: [pid_t] {
        all.compactMap { pid, p in
            p.name == "claude" || (p.name.first?.isNumber == true && executablePath(pid).contains("/claude/versions/")) ? pid : nil
        }
    }
    var codex: [pid_t] { all.compactMap { $1.name == "codex" ? $0 : nil } }

    func hasChild(of pid: pid_t, startedAfter t: Date) -> Bool {
        all.values.contains { $0.ppid == pid && $0.started >= t }
    }

    /// Apps with a claude or codex process inside them: Claude, ChatGPT/Codex, or the terminal you started one in.
    @MainActor
    func agentApps() -> Set<pid_t> {
        let apps = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
        var hosts = Set<pid_t>()
        for a in claude + codex {
            var p = a
            for _ in 0..<64 where p > 1 {
                if apps.contains(p) { hosts.insert(p); break }
                p = all[p]?.ppid ?? 0
            }
        }
        return hosts
    }
}

func executablePath(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
}

func workingDirectory(_ pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

// MARK: - Is an agent running, or waiting on you? Read the session logs Claude Code and Codex already write.

/// Where a session's latest turn stands, read from the end of its log.
enum TurnState {
    case done
    case busy                                           // the model is working, or a tool is running
    case tool(name: String, since: Date, cwd: String)   // a tool call that hasn't returned yet
}

struct Turn { let agent: String; let log: String; let waiting: Bool }

final class AgentLogs {
    private var seen: [String: (mtime: Date, state: TurnState)] = [:]
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Sessions with a turn in progress right now, each running or waiting on you.
    func turns(at now: Date, processes: Processes) -> [Turn] {
        var out: [Turn] = []
        for (agent, root, claude) in [("Claude Code", ".claude/projects", true), ("Codex", ".codex/sessions", false)] {
            for (log, lastWrite) in recentLogs(home.appendingPathComponent(root), claude: claude, now: now).sorted(by: { $0.key < $1.key }) {
                let quiet = now.timeIntervalSince(lastWrite) >= Rule.quietTurn
                switch state(log, claude: claude) {
                case .done:
                    continue
                case .busy:
                    if !quiet { out.append(Turn(agent: agent, log: log, waiting: false)) }
                case let .tool(name, since, cwd):
                    if AgentLogs.waitsOnYou(tool: name, since: since, cwd: cwd, now: now, processes: processes) {
                        if now.timeIntervalSince(since) < Rule.longestWait { out.append(Turn(agent: agent, log: log, waiting: true)) }
                    } else if !quiet {
                        out.append(Turn(agent: agent, log: log, waiting: false))
                    }
                }
            }
        }
        return out
    }

    /// A tool call that hasn't come back is waiting on you when it asks you a question, when a tool that
    /// finishes in a moment (reading or editing a file) is still pending, or when a shell command hasn't
    /// started yet. A running command shows up as a new process of the session's claude process; a
    /// permission prompt doesn't. Anything else (subagents, MCP tools, web fetches) counts as running.
    static func waitsOnYou(tool: String, since: Date, cwd: String, now: Date, processes: Processes) -> Bool {
        let age = now.timeIntervalSince(since)
        if ["AskUserQuestion", "ExitPlanMode"].contains(tool) { return true }
        if ["Read", "Write", "Edit", "MultiEdit", "NotebookEdit", "TodoWrite"].contains(tool) { return age > Rule.quickToolPrompt }
        guard tool == "Bash", age > Rule.commandPrompt else { return false }
        let all = processes.claude
        let owners = all.filter { workingDirectory($0) == cwd }   // the session's own claude process, by folder
        return !(owners.isEmpty ? all : owners).contains { processes.hasChild(of: $0, startedAfter: since.addingTimeInterval(-2)) }
    }

    /// Logs written in the last 30 minutes, with their last write. Claude Code keeps a session's subagents
    /// in <session>/subagents/, so their writes keep the parent session's turn alive.
    private func recentLogs(_ root: URL, claude: Bool, now: Date) -> [String: Date] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [:] }
        var logs: [String: Date] = [:]
        for case let url as URL in files {
            if url.lastPathComponent == "tool-results" { files.skipDescendants(); continue }
            guard url.pathExtension == "jsonl",
                  let m = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate,
                  now.timeIntervalSince(m) < max(Rule.quietTurn, Rule.longestWait) else { continue }
            var log = url.path
            if claude, let r = log.range(of: "/subagents/") { log = log[..<r.lowerBound] + ".jsonl" }
            logs[log] = max(logs[log] ?? .distantPast, m)
        }
        return logs
    }

    /// Looks back from the end of the log for the last line that starts, continues or ends a turn.
    private func state(_ path: String, claude: Bool) -> TurnState {
        let url = URL(fileURLWithPath: path)
        guard let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return .done }
        if let s = seen[path], s.mtime == m { return s.state }
        let lines = tail(url)
        // No marker in the last 256 KB: a turn is busy writing large tool output.
        var result: TurnState = lines.isEmpty ? .done : .busy
        for line in lines.reversed() {
            if let r = claude ? AgentLogs.claudeMarker(line) : AgentLogs.codexMarker(line) { result = r; break }
        }
        seen[path] = (m, result)
        return result
    }

    private func tail(_ url: URL, bytes: UInt64 = 256 * 1024) -> [Substring] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd() else { return [] }
        let start = end > bytes ? end - bytes : 0
        try? h.seek(toOffset: start)
        var lines = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self).split(separator: "\n")
        if start > 0, !lines.isEmpty { lines.removeFirst() }   // cut mid-line
        return lines
    }

    /// Claude Code: your prompt or a tool result means the model is working, and a reply that stops for a
    /// tool call means the tool runs next (or asks you first). A finished reply, the stop hook summary or an
    /// interrupt ends the turn.
    static func claudeMarker(_ line: Substring) -> TurnState? {
        guard line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"system\""),
              let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true else { return nil }
        let message = o["message"] as? [String: Any]
        switch o["type"] as? String {
        case "assistant":
            guard let stop = message?["stop_reason"] as? String else { return .busy }   // still streaming
            guard stop == "tool_use" else { return .done }
            let call = (message?["content"] as? [[String: Any]] ?? []).last { $0["type"] as? String == "tool_use" }
            guard let name = call?["name"] as? String, let at = (o["timestamp"] as? String).flatMap(stamp.date(from:)),
                  let cwd = o["cwd"] as? String else { return .busy }
            return .tool(name: name, since: at, cwd: cwd)
        case "user":
            let content = message?["content"]
            let texts = (content as? String).map { [$0] } ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            let notATurn = ["[Request interrupted", "<local-command", "<command-name>", "<command-message>"]
            return texts.contains { t in notATurn.contains { t.hasPrefix($0) } } ? .done : .busy
        case "system":
            return o["subtype"] as? String == "stop_hook_summary" ? .done : nil
        default:
            return nil
        }
    }

    /// Codex marks every turn with task_started and task_complete (or turn_aborted).
    static func codexMarker(_ line: Substring) -> TurnState? {
        guard line.contains("\"event_msg\""),
              let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              o["type"] as? String == "event_msg", let kind = (o["payload"] as? [String: Any])?["type"] as? String else { return nil }
        switch kind {
        case "task_started", "turn_started": return .busy
        case "task_complete", "turn_complete", "turn_aborted": return .done
        default: return nil
        }
    }
}

// MARK: - Are you working? Keyboard and mouse idle time, as in Midnight Oil. No permission needed.

func idleSeconds() -> Double {
    let kinds: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown, .rightMouseDown,
                                .scrollWheel, .leftMouseDragged, .flagsChanged]
    return kinds.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
}

func screenLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true || CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

struct Sample {
    var turns: [Turn] = []
    var idle: Double = 0
    var locked = false
    var front = ""
    var inAgentApp = false
    var bucket: Bucket = .away
    var running: [Turn] { turns.filter { !$0.waiting } }
    var waiting: [Turn] { turns.filter(\.waiting) }

    @MainActor
    static func take(_ logs: AgentLogs, at now: Date) -> Sample {
        var s = Sample()
        let processes = Processes.snapshot()
        s.turns = logs.turns(at: now, processes: processes)
        s.idle = idleSeconds()
        s.locked = screenLocked()
        let front = NSWorkspace.shared.frontmostApplication
        s.front = front?.localizedName ?? "?"
        if !s.turns.isEmpty, let f = front { s.inAgentApp = processes.agentApps().contains(f.processIdentifier) }
        s.bucket = classify(locked: s.locked, idle: s.idle, agentRunning: !s.running.isEmpty,
                            agentWaiting: !s.waiting.isEmpty, inAgentApp: s.inAgentApp)
        return s
    }

    static func names(_ turns: [Turn]) -> [String] { Array(Set(turns.map(\.agent))).sorted() }

    /// "Claude Code is", "Claude Code and Codex are"
    /// "Claude Code is", "Claude Code and Codex are", or with `compact` "2 agents are" when there's no room for names.
    static func who(_ turns: [Turn], compact: Bool = false) -> String {
        let n = names(turns)
        if compact, n.count > 1 { return "\(n.count) agents are" }
        return n.joined(separator: " and ") + (n.count > 1 ? " are" : " is")
    }

    var status: String { status(compact: false) }

    func status(compact: Bool) -> String {
        if !waiting.isEmpty { return Sample.who(waiting, compact: compact) + (bucket == .away ? " waiting on you · you’re away" : " waiting on you") }
        if running.isEmpty { return "No agent running" }
        let who = Sample.who(running, compact: compact)
        switch bucket {
        case .watching: return who + " running · you’re watching"
        case .alongside: return who + " running · you’re working alongside"
        case .away, .solo, .waiting: return who + " running · you’re away"
        }
    }
}

// MARK: - History: ~/Library/Application Support/Watched Pot/history.json

enum Store {
    /// Seconds per bucket per day, plus "agents": seconds any agent was running, whatever you were doing.
    struct File: Codable { var firstSeen: Date; var days: [String: [String: Int]] }
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(appName).appendingPathComponent("history.json")
    static var file = load()

    static func load() -> File {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url) {
            if let f = try? d.decode(File.self, from: data) { return f }
            // Never overwrite a history we can't read: keep it next to the new one.
            try? FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json"))
        }
        return File(firstSeen: Date(), days: [:])
    }
    static func add(_ secs: Int, _ key: String, on day: String) { file.days[day, default: [:]][key, default: 0] += secs }
    static func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(file).write(to: url, options: .atomic)
    }
    static func totals(_ day: String) -> Totals { Totals(secs: file.days[day] ?? [:]) }
}

enum Day {
    static let format: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    /// 2 AM on Friday still belongs to Thursday.
    static func of(_ t: Date) -> Date { Calendar.current.startOfDay(for: t.addingTimeInterval(-Double(Rule.dayStartHour) * 3600)) }
    static func key(_ t: Date) -> String { format.string(from: of(t)) }
}

struct Totals {
    var secs: [String: Int]
    subscript(_ b: Bucket) -> Double { Double(secs[b.rawValue] ?? 0) }
    var agents: Double { Double(secs["agents"] ?? 0) }
    var atMac: Double { self[.watching] + self[.waiting] + self[.alongside] + self[.solo] }
    func share(_ b: Bucket) -> Int { atMac > 0 && self[b] >= 60 ? Int((self[b] / atMac * 100).rounded()) : 0 }   // under a minute shows as 0m, so 0%
    /// "39%", or "<1%" for a minute or more that rounds down to nothing.
    func shareText(_ b: Bucket) -> String { share(b) == 0 && self[b] >= 60 ? "<1%" : "\(share(b))%" }
}

struct WeekDay { let label: String; let totals: Totals; let tracked: Bool; let isToday: Bool }

func lastSevenDays(_ now: Date = Date()) -> [WeekDay] {
    let today = Day.of(now), first = Day.of(Store.file.firstSeen)
    let name = DateFormatter()
    name.setLocalizedDateFormatFromTemplate("EEE")
    return (0..<7).map { i in
        let d = Calendar.current.date(byAdding: .day, value: i - 6, to: today)!
        return WeekDay(label: name.string(from: d), totals: Store.totals(Day.format.string(from: d)), tracked: d >= first, isToday: i == 6)
    }
}

func duration(_ s: Double) -> String {
    let m = Int(s / 60)
    if m < 60 { return "\(m)m" }
    return m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m"
}

func spokenDuration(_ s: Double) -> String {
    let m = Int(s / 60), h = m / 60, r = m % 60
    if m < 60 { return m == 1 ? "1 minute" : "\(m) minutes" }
    let hours = h == 1 ? "1 hour" : "\(h) hours"
    return r == 0 ? hours : "\(hours) \(r) minutes"
}

// MARK: - The pot (20 x 20 grid, y up, flat shapes, like Midnight Oil's lantern)

/// With no `contents` the pot is solid (menu bar, app icon). Otherwise its body is an outline, filled from the
/// bottom with layers whose fractions add up to 1. Steam rises while an agent is running.
func drawPot(in r: NSRect, flipped: Bool = false, ink: NSColor, contents: [(NSColor, Double)]? = nil,
             steam: Bool, steamInk: NSColor? = nil, line: CGFloat) {
    let k = min(r.width, r.height) / 20, w = line / k   // stroke width in grid units
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: r.midX - 10 * k, yBy: flipped ? r.midY + 10 * k : r.midY - 10 * k)
    t.scaleX(by: k, yBy: flipped ? -k : k)
    t.concat()
    func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }

    let body = NSBezierPath()
    body.move(to: P(3.6, 11))
    body.line(to: P(3.6, 4.6))
    body.curve(to: P(6.6, 1.4), controlPoint1: P(3.6, 2.7), controlPoint2: P(4.8, 1.4))
    body.line(to: P(13.4, 1.4))
    body.curve(to: P(16.4, 4.6), controlPoint1: P(15.2, 1.4), controlPoint2: P(16.4, 2.7))
    body.line(to: P(16.4, 11))
    body.close()
    if let layers = contents {
        NSGraphicsContext.saveGraphicsState()
        body.addClip()
        var y: CGFloat = 1.4
        for (color, f) in layers {
            let h = 9.6 * CGFloat(max(0, f))
            color.setFill()
            NSRect(x: 3.6, y: y, width: 12.8, height: h).fill()
            y += h
        }
        NSGraphicsContext.restoreGraphicsState()
        body.lineWidth = w
        ink.setStroke()
        body.stroke()
    } else {
        ink.setFill()
        body.fill()
    }
    ink.setFill()
    NSBezierPath(roundedRect: NSRect(x: 2.2, y: 11, width: 15.6, height: 1.8), xRadius: 0.9, yRadius: 0.9).fill()   // rim
    NSBezierPath(roundedRect: NSRect(x: 0.4, y: 7.8, width: 3.4, height: 1.6), xRadius: 0.8, yRadius: 0.8).fill()   // handles
    NSBezierPath(roundedRect: NSRect(x: 16.2, y: 7.8, width: 3.4, height: 1.6), xRadius: 0.8, yRadius: 0.8).fill()
    if steam {
        (steamInk ?? ink).setStroke()
        for x: CGFloat in [6.6, 10, 13.4] {
            let s = NSBezierPath()
            s.move(to: P(x, 14.2))
            s.curve(to: P(x, 19.4), controlPoint1: P(x + 1.7, 16), controlPoint2: P(x - 1.7, 17.6))
            s.lineWidth = w
            s.lineCapStyle = .round
            s.stroke()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
}

// MARK: - The view at the top of the menu: today bucket by bucket, then the pot for the last seven days

final class SummaryView: NSView {
    static let width: CGFloat = 300
    var sample = Sample()
    var today = Totals(secs: [:])
    var week: [WeekDay] = []
    var drawsBackground = false   // only for --preview

    override var isFlipped: Bool { true }

    /// Today's time at the Mac, bucket by bucket. Waiting on you only shows on days it happened.
    var rows: [Bucket] { [.watching, .waiting, .alongside, .solo].filter { $0 != .waiting || today[$0] >= 60 } }

    /// Tall enough for today's rows and the pot, with nothing to spare.
    var fittingHeight: CGFloat { 207 + CGFloat(rows.count) * 21 }

    /// The last 7 days added up, counting only days since the app was installed.
    private var potTotals: Totals {
        var sum = Totals(secs: [:])
        for d in week where d.tracked { for (k, v) in d.totals.secs { sum.secs[k, default: 0] += v } }
        return sum
    }
    private var potTitle: String {
        guard let first = week.first(where: \.tracked), !week[0].tracked else { return "Last 7 days" }
        return first.isToday ? "Today" : "Since \(first.label)"
    }

    @discardableResult
    private func text(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, align: NSTextAlignment = .left) -> NSSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (s as NSString).size(withAttributes: attrs)
        (s as NSString).draw(at: NSPoint(x: align == .right ? x - size.width : x, y: y), withAttributes: attrs)
        return size
    }

    /// A big number with a small label after it, sharing one baseline.
    private func figure(_ value: String, _ size: CGFloat, label: String, x: CGFloat, y: CGFloat) {
        let big = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .light), small = NSFont.systemFont(ofSize: 13)
        let w = text(value, big, .labelColor, x: x - 1, y: y).width
        text(label, small, .secondaryLabelColor, x: x + w + 5, y: y + big.ascender - small.ascender)
    }

    override func draw(_ dirtyRect: NSRect) {
        if drawsBackground { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
        let pad: CGFloat = 14, W = bounds.width, body = NSFont.systemFont(ofSize: 13), small = NSFont.systemFont(ofSize: 11.5)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        var y: CGFloat = 6

        let room = W - pad * 2, full = sample.status(compact: false)
        let fits = (full as NSString).size(withAttributes: [.font: small]).width <= room
        text(fits ? full : sample.status(compact: true), small, .secondaryLabelColor, x: pad, y: y)
        y += 22
        figure(duration(today[.watching]), 30, label: "watching agents today", x: pad, y: y)
        y += 42
        text("Agents ran \(duration(today.agents)) · at your Mac \(duration(today.atMac))", small, .secondaryLabelColor, x: pad, y: y)
        y += 26

        // Today, bucket by bucket. The dots are also the key to the pot below.
        for b in rows {
            b.color.setFill()
            NSBezierPath(ovalIn: NSRect(x: pad, y: y + 5, width: 8, height: 8)).fill()
            text(b.title, body, .labelColor, x: pad + 16, y: y)
            text(duration(today[b]), digits, .labelColor, x: W - pad - 44, y: y, align: .right)
            text(today.shareText(b), digits, .secondaryLabelColor, x: W - pad, y: y, align: .right)
            y += 21
        }
        y += 6
        NSColor.separatorColor.setFill()
        NSRect(x: pad, y: y, width: W - pad * 2, height: 1).fill()
        y += 13

        // The pot: the last 7 days added up, solo work at the bottom and watching on top.
        let sum = potTotals
        let pot = NSRect(x: pad - 4, y: y, width: 84, height: 84)
        let layers = sum.atMac > 0 ? [Bucket.solo, .alongside, .waiting, .watching].map { ($0.color, sum[$0] / sum.atMac) } : []
        drawPot(in: pot, flipped: true, ink: .secondaryLabelColor, contents: layers,
                steam: !sample.running.isEmpty, steamInk: .tertiaryLabelColor, line: 1.5)
        let tx = pot.maxX + 12
        text(potTitle, .systemFont(ofSize: 12, weight: .semibold), .labelColor, x: tx, y: y + 4)
        figure(duration(sum[.watching]), 22, label: "watching", x: tx, y: y + 21)
        text("\(sum.shareText(.watching)) of your time at the Mac", small, .secondaryLabelColor, x: tx, y: y + 52)
        text("Agents ran \(duration(sum.agents))", small, .secondaryLabelColor, x: tx, y: y + 68)
    }

    // VoiceOver reads the whole summary as one piece of text.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? {
        let split = rows.map { "\($0.title) \(spokenDuration(today[$0]))" }.joined(separator: ", ")
        let sum = potTotals
        return "\(sample.status). Today: \(split). Agents ran \(spokenDuration(today.agents)). "
            + "\(potTitle): watching \(spokenDuration(sum[.watching])), \(sum.share(.watching)) percent of your time at the Mac. "
            + "Agents ran \(spokenDuration(sum.agents))."
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let summary = SummaryView(frame: NSRect(x: 0, y: 0, width: SummaryView.width, height: 270))
    let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    let awakeItem = NSMenuItem(title: "Keep Mac Awake While Agents Run", action: #selector(toggleAwake), keyEquivalent: "")
    // Before admin access is granted the menu shows the button; after, the toggle.
    let grantItem = NSMenuItem(title: "Allow Awake With Lid Closed (Admin, Beta)…", action: #selector(grantLid), keyEquivalent: "")
    let lidItem = NSMenuItem(title: "Keep Awake With Lid Closed Until Agents Finish", action: #selector(toggleLid), keyEquivalent: "")
    let removeItem = NSMenuItem(title: "Remove Lid-Closed Access…", action: #selector(removeLid), keyEquivalent: "")
    var warnedStuck = false   // told you once that sleep couldn't be turned back on
    var awake: IOPMAssertionID?   // our request to macOS not to idle-sleep, held only while an agent runs
    let logs = AgentLogs()
    let trace = CommandLine.arguments.contains("--trace")
    var sample = Sample()
    var lastTick = Date()
    var timer: Timer?
    var stopSignals: [DispatchSourceSignal] = []
    // A quiet stretch that reaches 5 minutes is Away from its start, so remember what it was credited as.
    var quietSince = Date.distantPast
    var quietLedger: [(day: String, bucket: Bucket, secs: Int)] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        // `kill`, `pkill` and Ctrl-C end an app without a normal quit. Route them through terminate, so
        // applicationWillTerminate turns lid sleep back on.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            source.resume()
            stopSignals.append(source)
        }
        let menu = NSMenu()
        menu.delegate = self
        let top = NSMenuItem()
        summary.autoresizingMask = [.width]   // fill the menu edge to edge if anything ever widens it
        top.view = summary
        menu.addItem(top)
        menu.addItem(.separator())
        // Settings live in a submenu, so their long names don't stretch the menu past the summary.
        let settings = NSMenu()
        loginItem.target = self
        settings.addItem(loginItem)
        awakeItem.target = self
        settings.addItem(awakeItem)
        for i in [grantItem, lidItem, removeItem] {
            i.target = self
            i.indentationLevel = 1
            settings.addItem(i)
        }
        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settingsItem.submenu = settings
        menu.addItem(settingsItem)
        let quit = NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        item.button?.imagePosition = .imageLeft
        item.button?.setAccessibilityLabel(appName)

        let t = Timer(timeInterval: Rule.tick, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        awakeItem.state = keepAwake ? .on : .off
        showLidItems()
        tick()
    }

    func showLidItems() {
        let stuck = !Lid.ready && Lid.heldByUs   // the rule was removed while sleep was off
        grantItem.isHidden = Lid.ready || stuck
        lidItem.isHidden = !Lid.ready
        lidItem.state = keepAwakeLidClosed ? .on : .off
        removeItem.isHidden = !Lid.ready && !stuck
        removeItem.title = stuck ? "Turn Sleep Back On (Admin)…" : "Remove Lid-Closed Access…"
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        (menuItem !== lidItem && menuItem !== grantItem) || keepAwake   // only applies while Keep Mac Awake is on
    }

    func applicationWillTerminate(_ note: Notification) {
        holdLid(false)   // never leave SleepDisabled on behind us
    }

    @objc func tick() {
        let now = Date()
        let secs = Int(min(now.timeIntervalSince(lastTick), 2 * Rule.tick).rounded())   // don't count time the Mac was asleep
        lastTick = now
        sample = Sample.take(logs, at: now)
        record(sample, secs: secs, at: now)
        updateAwake()
        if trace {
            let t = DateFormatter.localizedString(from: now, dateStyle: .none, timeStyle: .medium)
            let agents = sample.turns.isEmpty ? "none" : sample.turns.map { $0.agent + ($0.waiting ? " (waiting)" : "") }.joined(separator: ", ")
            let lid = Lid.heldByUs ? "  lid: sleep off" : ""
            print("\(t)  \(sample.bucket.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) +\(secs)s  agents: \(agents)  idle: \(Int(sample.idle))s  "
                  + "front: \(sample.front)\(sample.inAgentApp ? " (agent's app)" : "")\(sample.locked ? "  locked" : "")\(lid)")
            fflush(stdout)
        }
        refresh()
    }

    func record(_ s: Sample, secs: Int, at now: Date) {
        let lastInput = now.addingTimeInterval(-s.idle)
        if lastInput.timeIntervalSince(quietSince) > 1 { quietSince = lastInput; quietLedger.removeAll() }
        guard secs > 0 else { return }
        let day = Day.key(now)
        if s.bucket == .away {
            for q in quietLedger { Store.add(-q.secs, q.bucket.rawValue, on: q.day); Store.add(q.secs, Bucket.away.rawValue, on: q.day) }
            quietLedger.removeAll()
        } else {
            quietLedger.append((day, s.bucket, secs))
        }
        Store.add(secs, s.bucket.rawValue, on: day)
        if !s.running.isEmpty { Store.add(secs, "agents", on: day) }
        Store.save()
    }

    func refresh() {
        let today = Store.totals(Day.key(Date()))
        summary.sample = sample
        summary.today = today
        summary.week = lastSevenDays()
        summary.setFrameSize(NSSize(width: summary.frame.width, height: summary.fittingHeight))
        summary.needsDisplay = true
        guard let b = item.button else { return }
        let running = !sample.running.isEmpty
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
            drawPot(in: r, ink: .black, steam: running, line: 1.3)
            return true
        }
        icon.isTemplate = true   // black on light menu bars, white on dark
        b.image = icon
        b.attributedTitle = NSAttributedString(string: " " + duration(today[.watching]), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)])
        b.toolTip = "\(duration(today[.watching])) watching today. \(sample.status)."
        b.setAccessibilityValue("\(spokenDuration(today[.watching])) watching today")
    }

    // MARK: Keep the Mac awake while an agent runs

    /// On unless you turn it off. Stored in the app's own preferences.
    var keepAwake: Bool {
        get { UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepAwake") }
    }

    @objc func toggleAwake() {
        keepAwake.toggle()
        awakeItem.state = keepAwake ? .on : .off
        updateAwake()
    }

    func updateAwake() {
        let on = keepAwake && !sample.running.isEmpty
        holdLid(on && keepAwakeLidClosed && Lid.ready && Lid.batteryOK)
        holdAwake(on && !Lid.heldByUs)   // disablesleep already blocks idle sleep; otherwise ask as caffeinate -i does
    }

    /// Turned on when you grant admin access; untick it to let a closed lid sleep the Mac again.
    var keepAwakeLidClosed: Bool {
        get { UserDefaults.standard.bool(forKey: "keepAwakeLidClosed") }
        set { UserDefaults.standard.set(newValue, forKey: "keepAwakeLidClosed") }
    }

    /// The button: asks macOS for an administrator password once (its own prompt) and installs the sudoers rule.
    @objc func grantLid() {
        NSApp.activate(ignoringOtherApps: true)
        guard Lid.install() else {
            let a = NSAlert()
            a.messageText = "Lid-closed mode wasn’t set up"
            a.informativeText = "The password prompt was cancelled, or the rule couldn’t be installed."
            a.runModal()
            return
        }
        keepAwakeLidClosed = true   // you asked for it, so it starts on
        showLidItems()
        updateAwake()
    }

    /// The toggle, once admin access is granted.
    @objc func toggleLid() {
        keepAwakeLidClosed.toggle()
        showLidItems()
        updateAwake()
    }

    /// Turns SleepDisabled on while an agent runs and off when it stops. If the lid is already closed when it
    /// stops, the Mac is put to sleep straight away rather than staying awake in your bag. Because whether we hold
    /// it is saved, a crash is undone on the next tick after the app opens again.
    func holdLid(_ on: Bool) {
        if on {
            // Only turn sleep off while we can still turn it back on, and keep a watchdog for if the app dies.
            if !Lid.heldByUs, Lid.canRestore { Lid.disableSleep(true) }
            if Lid.heldByUs { Lid.startWatchdog() }
        } else if Lid.heldByUs {
            if Lid.disableSleep(false) {
                if Lid.closed { Lid.sleepNow() }
            } else if !warnedStuck {
                warnedStuck = true
                showLidItems()
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = "Sleep is still turned off"
                a.informativeText = "Watched Pot lost the access it needs to turn sleep back on. Choose Turn Sleep Back On (Admin)… "
                    + "in its menu, or run: sudo pmset -a disablesleep 0"
                a.runModal()
            }
        }
    }

    /// Turns sleep back on and removes the sudoers rule, with one administrator prompt.
    @objc func removeLid() {
        NSApp.activate(ignoringOtherApps: true)
        guard Lid.remove() else { return }   // the prompt was cancelled
        keepAwakeLidClosed = false
        warnedStuck = false
        showLidItems()
        updateAwake()
    }

    /// Asks macOS not to sleep from idleness, the same request `caffeinate -i` makes. The screen can still turn
    /// off and lock, closing the lid still sleeps, and the request ends with the turn (or when the app quits).
    func holdAwake(_ on: Bool) {
        if on, awake == nil {
            var id: IOPMAssertionID = 0
            let reason = "\(Sample.who(sample.running)) running" as CFString
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id) == kIOReturnSuccess { awake = id }
        } else if !on, let id = awake {
            IOPMAssertionRelease(id)
            awake = nil
        }
    }

    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
            if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Couldn’t change Open at Login"
            a.informativeText = error.localizedDescription + "\n\nMove \(appName) to your Applications folder and try again."
            a.runModal()
        }
    }
}

// MARK: - Keep the Mac awake with the lid closed (opt-in, needs an administrator once)

/// Closing a MacBook's lid sleeps it whatever an app asks, unless the system-wide SleepDisabled setting is on,
/// which only root can change (`pmset -a disablesleep 1`). Turning the option on asks once for an administrator
/// password to add a sudoers rule that lets this user run exactly those two pmset commands, nothing else.
enum Lid {
    static let rulePath = "/etc/sudoers.d/watched-pot"   // no dot in the name: sudo skips files that have one
    static var ready: Bool { FileManager.default.fileExists(atPath: rulePath) }

    /// Whether we turned SleepDisabled on and haven't turned it off yet. Saved, so a crash is undone at next launch.
    static var heldByUs: Bool {
        get { UserDefaults.standard.bool(forKey: "lidHeld") }
        set { UserDefaults.standard.set(newValue, forKey: "lidHeld") }
    }

    @discardableResult
    static func disableSleep(_ on: Bool) -> Bool {
        guard run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]) else { return false }
        heldByUs = on
        return true
    }

    static func sleepNow() { run("/usr/bin/pmset", ["sleepnow"]) }

    /// This user can still turn sleep back on without a password: checked right before turning it off, by doing
    /// it (sleep is still on at that point, so it changes nothing). `sudo -l` can't tell: for an admin it says yes
    /// to any command, password or not.
    static var canRestore: Bool { run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]) }

    /// A tiny shell loop that outlives the app. Once the app's process is gone (force quit, crash, kill -9),
    /// it turns sleep back on if the app was still holding it off. One per app run.
    static var watchdog: Process?
    static func startWatchdog() {
        guard watchdog?.isRunning != true else { return }
        let domain = Bundle.main.bundleIdentifier ?? "local.watchedpot"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \(getpid()) 2>/dev/null; do /bin/sleep 5; done; "
            + "[ \"$(/usr/bin/defaults read \(domain) lidHeld 2>/dev/null)\" = 1 ] && "
            + "/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0 && /usr/bin/defaults write \(domain) lidHeld -bool false"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        watchdog = p
    }

    /// Turns sleep back on and removes the rule, with one administrator prompt.
    static func remove() -> Bool {
        let shell = "/usr/bin/pmset -a disablesleep 0 && /bin/rm -f \(rulePath)"
        let prompt = "Watched Pot will turn sleep back on and remove its lid-closed access."
        guard run("/usr/bin/osascript", ["-e", "do shell script \"\(shell)\" with prompt \"\(prompt)\" with administrator privileges"]) else { return false }
        heldByUs = false
        return true
    }

    /// Asks for an administrator password once and installs the sudoers rule, checked by visudo first.
    static func install() -> Bool {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let shell = "t=$(/usr/bin/mktemp) && echo '\(rule)' > $t && /usr/sbin/visudo -cf $t >/dev/null"
            + " && /usr/bin/install -m 0440 -o root -g wheel $t \(rulePath); r=$?; rm -f $t; exit $r"
        let prompt = "Watched Pot wants to keep your Mac awake with the lid closed while an AI agent runs. "
            + "This lets it run only pmset -a disablesleep 0 and 1 without asking again."
        return run("/usr/bin/osascript", ["-e", "do shell script \"\(shell)\" with prompt \"\(prompt)\" with administrator privileges"])
    }

    /// The lid is closed and that would normally sleep the Mac. With an external display and power plugged in
    /// (clamshell mode) a closed lid doesn't sleep it, and neither do we.
    static var closed: Bool { flag("AppleClamshellState") && flag("AppleClamshellCausesSleep") }

    static func flag(_ key: String) -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? Bool) ?? false
    }

    /// Plugged in, or the battery has at least 20% left.
    static var batteryOK: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return true }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            if d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
               let cap = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0,
               cap * 100 / max < 20 { return false }
        }
        return true
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

// MARK: - Command line: --now explains the current sample, --preview and --iconset render images

@MainActor
func printNow() {
    let now = Date(), s = Sample.take(AgentLogs(), at: now), t = Store.totals(Day.key(now))
    print("Agents running:  \(s.running.isEmpty ? "none" : Sample.names(s.running).joined(separator: ", "))")
    print("Waiting on you:  \(s.waiting.isEmpty ? "none" : Sample.names(s.waiting).joined(separator: ", "))")
    for t in s.turns { print("  \(t.agent)\(t.waiting ? " (waiting on you)" : ""): \(t.log)") }
    print("Last input:      \(Int(s.idle))s ago")
    print("Screen locked:   \(s.locked ? "yes" : "no")")
    print("Front app:       \(s.front)\(s.inAgentApp ? " (an agent runs in it)" : "")")
    print("This sample:     \(s.bucket.title)")
    print("Today so far:    " + Bucket.allCases.map { "\($0.title) \(duration(t[$0]))" }.joined(separator: ", ")
          + ". Agents ran \(duration(t.agents)).")
    print("History:         \(Store.url.path)")
}

@MainActor
enum Render {
    static func png(_ w: CGFloat, _ h: CGFloat, to url: URL, scale: CGFloat = 2, _ body: () -> Void) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * scale), pixelsHigh: Int(h * scale), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: w, height: h)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        body()
        NSGraphicsContext.restoreGraphicsState()
        try! rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    /// The menu's summary with your real history, light and dark, for checking the layout.
    static func preview(to dir: String) {
        let gap: CGFloat = 16
        let out = URL(fileURLWithPath: dir).appendingPathComponent("preview.png")
        var views: [SummaryView] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let v = SummaryView(frame: NSRect(x: 0, y: 0, width: SummaryView.width, height: 100))
            v.appearance = NSAppearance(named: name)
            v.drawsBackground = true
            v.sample = Sample.take(AgentLogs(), at: Date())
            v.today = Store.totals(Day.key(Date()))
            v.week = lastSevenDays()
            v.setFrameSize(NSSize(width: SummaryView.width, height: v.fittingHeight))
            views.append(v)
        }
        let s = views[0].frame.size
        let reps = views.map { v -> NSBitmapImageRep in
            let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
            v.cacheDisplay(in: v.bounds, to: r)
            return r
        }
        png(s.width * 2 + gap * 3, s.height + gap * 2, to: out) {
            NSColor(white: 0.5, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: s.width * 2 + gap * 3, height: s.height + gap * 2).fill()
            for (i, r) in reps.enumerated() { r.draw(in: NSRect(x: gap + CGFloat(i) * (s.width + gap), y: gap, width: s.width, height: s.height)) }
        }
        print("Wrote \(out.path)")
    }

    /// A white pot with orange steam on a dark tile, drawn here so the repo needs no image files.
    static func iconset(to dir: String) {
        let url = URL(fileURLWithPath: dir)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                           ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
            let s = CGFloat(px)
            png(s, s, to: url.appendingPathComponent("icon_\(name).png"), scale: 1) {
                let tile = NSBezierPath(roundedRect: NSRect(x: s * 0.098, y: s * 0.098, width: s * 0.804, height: s * 0.804),
                                        xRadius: s * 0.18, yRadius: s * 0.18)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
                shadow.shadowBlurRadius = s * 0.025
                shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
                shadow.set()
                NSColor(white: 0.08, alpha: 1).setFill()
                tile.fill()
                NSGraphicsContext.restoreGraphicsState()
                drawPot(in: NSRect(x: s * 0.2, y: s * 0.19, width: s * 0.6, height: s * 0.6), ink: .white, steam: true,
                        steamInk: NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1), line: max(1, s * 0.03))
            }
        }
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
if args.contains("--now") {
    MainActor.assumeIsolated { printNow() }
    exit(0)
}
if let i = args.firstIndex(of: "--preview"), i + 1 < args.count {
    MainActor.assumeIsolated { Render.preview(to: args[i + 1]) }
    exit(0)
}
if let i = args.firstIndex(of: "--iconset"), i + 1 < args.count {
    MainActor.assumeIsolated { Render.iconset(to: args[i + 1]) }
    exit(0)
}
// One copy at a time, or two would count the same minutes into one history.
if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.watchedpot")
    .contains(where: { $0.processIdentifier != getpid() }) {
    print("\(appName) is already running.")
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
