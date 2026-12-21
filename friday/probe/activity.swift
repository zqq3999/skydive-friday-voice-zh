import AppKit
import CoreAudio
// Samples Skydive activity signals every 0.5 s while Skydive is listening, with
// labelled phases (research tool).
//
// Usage:
//   activity [--schedule quiet:60,speech:60,request:90,quiet:60] [--condition TEXT]
//            [--tsv PATH] [SECONDS]
//   A bare SECONDS (old form) records one "unlabelled" phase of that length.
//
// While recording, type a key and press Return:
//   s  request spoken now        e  Skydive's reply ended   (stamped when Return is pressed)
//   x  Skydive replied to speech (relabel this speech period as a request)
//   n TEXT  free note
//
// Writes a human log to stdout (changes, phases, marks) and one row per sample to the TSV.

let phaseNames: Set<String> = ["quiet", "speech", "request", "longwait", "unlabelled"]
struct Phase { let name: String; let seconds: Double }

var schedule: [Phase] = [Phase(name: "quiet", seconds: 60), Phase(name: "speech", seconds: 60),
                         Phase(name: "request", seconds: 60), Phase(name: "quiet", seconds: 60),
                         Phase(name: "request", seconds: 60)]
var condition = "none"
var tsvPath = "activity-\(Int(Date().timeIntervalSince1970)).tsv"
do {
    var args = Array(CommandLine.arguments.dropFirst())
    func fail(_ m: String) -> Never { FileHandle.standardError.write((m + "\n").data(using: .utf8)!); exit(2) }
    while !args.isEmpty {
        let a = args.removeFirst()
        func value() -> String {
            if args.isEmpty { fail("\(a) needs a value") }
            return args.removeFirst()
        }
        switch a {
        case "--schedule":
            schedule = try value().split(separator: ",").map { item in
                let p = item.split(separator: ":")
                guard p.count == 2, phaseNames.contains(String(p[0])), let s = Double(p[1]), s > 0 else {
                    throw NSError(domain: "schedule", code: 0, userInfo: [NSLocalizedDescriptionKey: "bad phase '\(item)'; use name:seconds with name in \(phaseNames.sorted())"])
                }
                return Phase(name: String(p[0]), seconds: s)
            }
        case "--condition": condition = value()
        case "--tsv": tsvPath = value()
        default:
            guard let s = Double(a), s > 0 else { fail("unknown argument \(a)") }
            schedule = [Phase(name: "unlabelled", seconds: s)]
        }
    }
} catch { FileHandle.standardError.write("\(error.localizedDescription)\n".data(using: .utf8)!); exit(2) }

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first else { print("Skydive not running"); exit(1) }
let pid = app.processIdentifier

func out(_ s: String) { print(s); fflush(stdout) }
func windows() -> String {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
        .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }
        .map { w in let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]; return "L\(w[kCGWindowLayer as String] ?? 0):\(b["Width"] ?? 0)x\(b["Height"] ?? 0)@\(b["X"] ?? 0),\(b["Y"] ?? 0)" }
        .sorted().joined(separator: " ")
}
func processObjects() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    _ = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}
func skydiveOutput() -> Bool {
    for id in processObjects() {
        var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var p: pid_t = 0; var s = UInt32(4); _ = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &p)
        if p == pid { a.mSelector = kAudioProcessPropertyIsRunningOutput; var v: UInt32 = 0; _ = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &v); return v != 0 }
    }
    return false
}
func cpuSeconds() -> Double {
    var info = proc_taskinfo()
    let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
    return n > 0 ? Double(info.pti_total_user + info.pti_total_system) * Double(tb.numer) / Double(tb.denom) / 1e9 : -1
}
func capturing() -> Bool {
    for id in processObjects() {
        var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var b: Unmanaged<CFString>?; var s = UInt32(8)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &b) == 0, let v = b, (v.takeRetainedValue() as String) == "com.apple.replayd" else { continue }
        a.mSelector = kAudioProcessPropertyIsRunningInput; var on: UInt32 = 0; s = 4; _ = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &on); return on != 0
    }
    return false
}

// Key marks: read stdin lines on a background thread, stamped when typed.
let markLock = NSLock()
var pendingMarks: [(Date, String)] = []
Thread.detachNewThread {
    while let line = readLine() {
        let l = line.trimmingCharacters(in: .whitespaces)
        // A note takes the whole line; otherwise every s/e/x letter counts, so "se" is two marks.
        var found: [String] = []
        if l.first == "n" {
            found = ["note: " + l.dropFirst().trimmingCharacters(in: .whitespaces)]
        } else {
            for ch in l {
                switch ch {
                case "s": found.append("request-spoken")
                case "e": found.append("reply-ended")
                case "x": found.append("speech-answered")
                default: break
                }
            }
        }
        if !found.isEmpty { markLock.lock(); pendingMarks += found.map { (Date(), $0) }; markLock.unlock() }
    }
}

let total = schedule.reduce(0) { $0 + $1.seconds }
out("condition: \(condition)")
out("schedule (from listening start): " + {
    var t = 0.0
    return schedule.map { p in defer { t += p.seconds }; return "\(p.name) \(Int(t))-\(Int(t + p.seconds))s" }.joined(separator: ", ")
}())
out("keys: s=request spoken  e=reply ended  x=Skydive answered speech  n TEXT=note  (then Return)")
out("waiting for Skydive to start listening...")
while !capturing() { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
let start = Date()
out("listening started at \(start)")

guard FileManager.default.createFile(atPath: tsvPath, contents: nil), let tsv = FileHandle(forWritingAtPath: tsvPath) else { out("cannot write \(tsvPath)"); exit(1) }
func row(_ cols: [String]) { tsv.write((cols.joined(separator: "\t") + "\n").data(using: .utf8)!) }
row(["t", "phase", "cpu_pct", "win_changed", "win_count", "audio_out", "synthetic", "marks"])

func phase(at t: Double) -> (index: Int, phase: Phase)? {
    var acc = 0.0
    for (i, p) in schedule.enumerated() { acc += p.seconds; if t < acc { return (i, p) } }
    return nil
}
func phaseStart(_ index: Int) -> Double { schedule.prefix(index).reduce(0) { $0 + $1.seconds } }

// Take a CPU baseline half a second before the first sample, so sample one covers a real interval.
var lastW = "", lastOut: Bool? = nil, lastCPU = cpuSeconds(), lastSample = Date()
RunLoop.current.run(until: Date().addingTimeInterval(0.5))
var currentPhase = -1, warned = -1
var cpuLine: [String] = []
while true {
    let now = Date(), t = now.timeIntervalSince(start)
    guard let (pi, p) = phase(at: t) else { break }
    let ts = String(format: "%6.1f", t)
    if pi != currentPhase { out("\(ts)s PHASE \(p.name) (\(Int(p.seconds))s)"); currentPhase = pi }
    if pi + 1 < schedule.count, warned != pi, phaseStart(pi + 1) - t <= 5 {
        out("\(ts)s next: \(schedule[pi + 1].name) in \(Int((phaseStart(pi + 1) - t).rounded()))s"); warned = pi
    }
    markLock.lock(); let marks = pendingMarks; pendingMarks.removeAll(); markLock.unlock()
    for (d, m) in marks { out(String(format: "%6.1fs MARK %@ (phase %@)", d.timeIntervalSince(start), m, p.name)) }

    let w = windows(), wChanged = w != lastW && !lastW.isEmpty
    if w != lastW { out("\(ts)s windows: \(w)"); lastW = w }
    let o = skydiveOutput(); if o != lastOut { out("\(ts)s skydive audio output: \(o)"); lastOut = o }
    let combined = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    let hid = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    let synthetic = hid - combined > 0.6
    if synthetic { out("\(ts)s synthetic input seen (combined idle \(String(format: "%.1f", combined))s < hardware idle \(String(format: "%.1f", hid))s)") }
    let c = cpuSeconds(), dt = max(now.timeIntervalSince(lastSample), 0.001)
    let pct = (c - lastCPU) / dt * 100
    lastCPU = c; lastSample = now
    if pct >= 40 { out("\(ts)s cpu \(Int(pct))%") }
    cpuLine.append(String(format: "%.0f", pct))
    row([String(format: "%.1f", t), p.name, String(format: "%.0f", pct), wChanged ? "1" : "0",
         String(w.isEmpty ? 0 : w.split(separator: " ").count), o ? "1" : "0", synthetic ? "1" : "0",
         marks.map { $0.1 }.joined(separator: ";")])

    if !capturing() { out("\(ts)s capture ended (phase \(p.name)); recording stops early"); break }
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
}
try? tsv.close()
out("done after \(String(format: "%.0f", min(Date().timeIntervalSince(start), total)))s; samples in \(tsvPath)")
out("skydive CPU % per sample: " + cpuLine.joined(separator: " "))
