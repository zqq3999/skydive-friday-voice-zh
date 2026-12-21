// Friday — a quiet idle reminder beside Skydive, with a guarded auto-stop.
//
// Supported mechanisms only:
//   * Detection: Skydive's own panel state read through the public macOS
//     accessibility interface (button labels, and whether the pill reads exactly
//     "Listening"; the pill's text is never stored or logged). Fallbacks when the
//     panel can't be read: public CoreAudio process objects (is replayd capturing the
//     mic?) and CGEventSource keyboard/mouse idle. Placement uses public CGWindowList
//     bounds (no titles, no pixels).
//   * Stopping: the documented Skydive control, "press Esc twice within one
//     second", delivered as ordinary key presses after bringing Skydive to the
//     front with NSRunningApplication.activate. Requires Accessibility.
// Nothing here reads Skydive's files, memory, network traffic or private APIs.

import AppKit
import ApplicationServices
import CoreAudio

import Carbon.HIToolbox

// MARK: - Settings

struct Settings {
    var skydiveBundleID = "com.openai.sky.dive"
    var captureBundleID = "com.apple.replayd"
    var listeningLayer = 106          // Skydive's on-screen layer while listening (observed)
    var overlayLayers = 103...104     // candidate layers for the small overlay (observed)
    var remindAfter: TimeInterval = 300
    var autoStop = false              // opt-in only
    var stopAfter: TimeInterval = 600
    var countdown: TimeInterval = 30
    var snooze: TimeInterval = 900
    var poll: TimeInterval = 1
    var speak = true
    var speakCommand = ""             // set by the launcher: path to bin/friday-voice
    var usePanel = true               // --no-panel: ignore Skydive's panel (tests the fallback path)
    var enabled = true                // menu: Pause / Resume monitoring
    var greet = true                  // menu: Greet When Skydive Starts

    /// Saved menu choices (UserDefaults for local.skydive-friday-voice.friday).
    static let savedKeys = ["remindAfter", "autoStop", "stopAfter", "speak", "enabled", "greet"]
    mutating func loadSaved() {
        let d = UserDefaults.standard
        if d.object(forKey: "remindAfter") != nil { remindAfter = d.double(forKey: "remindAfter") }
        if d.object(forKey: "autoStop") != nil { autoStop = d.bool(forKey: "autoStop") }
        if d.object(forKey: "stopAfter") != nil { stopAfter = d.double(forKey: "stopAfter") }
        if d.object(forKey: "speak") != nil { speak = d.bool(forKey: "speak") }
        if d.object(forKey: "enabled") != nil { enabled = d.bool(forKey: "enabled") }
        if d.object(forKey: "greet") != nil { greet = d.bool(forKey: "greet") }
        // Default voice command: bin/friday-voice in the project, recorded by build.sh.
        if speakCommand.isEmpty, let path = Bundle.main.object(forInfoDictionaryKey: "FridayVoiceCommand") as? String {
            speakCommand = path
        }
    }

    static func parse(_ args: [String]) -> (Settings, String) {
        var s = Settings()
        s.loadSaved()                 // command-line flags below override saved choices for this run only
        var mode = "run"
        var i = 0
        func value() -> String { i += 1; return i < args.count ? args[i] : "" }
        while i < args.count {
            switch args[i] {
            case "--status": mode = "status"
            case "--test-stop": mode = "test-stop"
            case "--remind-after": s.remindAfter = TimeInterval(value()) ?? s.remindAfter
            case "--auto-stop": s.autoStop = true
            case "--no-auto-stop": s.autoStop = false
            case "--stop-after": s.stopAfter = TimeInterval(value()) ?? s.stopAfter
            case "--countdown": s.countdown = TimeInterval(value()) ?? s.countdown
            case "--snooze": s.snooze = TimeInterval(value()) ?? s.snooze
            case "--no-speak": s.speak = false
            case "--speak-command": s.speakCommand = value()
            case "--no-panel": s.usePanel = false
            case "--request-accessibility": mode = "request-accessibility"

            default: break   // ignore unknown (e.g. -NSDocumentRevisionsDebugMode from Xcode/open)
            }
            i += 1
        }
        s.stopAfter = max(s.stopAfter, s.remindAfter)
        return (s, mode)
    }
}

// MARK: - Logging

enum Log {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Friday", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("friday.log")
    }()
    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        FileHandle.standardError.write(line.data(using: .utf8)!)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: url)
        }
    }
}

// MARK: - Detection

/// What Skydive's own panel says, read through the macOS accessibility interface.
/// Observed, not documented by OpenAI.
enum PanelState: String {
    case unavailable    // no Accessibility permission, or the panel wasn't found
    case notListening   // "Speak to Skydive" button
    case connecting     // "Cancel voice connection" button
    case listeningIdle  // pill / mute button value is exactly "Listening"
    case working        // pill value is something else (task text), or ambiguous
}

enum PanelReader {
    static let launcherTitle = "Skydive Launcher"
    static let idleWord = "listening"

    static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    /// Reads only the "Skydive Launcher" window. Never performs actions or sets values,
    /// and never logs or keeps the pill's text: it is compared with "Listening" and dropped.
    static func read(pid: pid_t) -> PanelState {
        guard AXIsProcessTrusted() else { return .unavailable }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        guard let launcher = windows.first(where: { (attr($0, kAXTitleAttribute) as? String) == launcherTitle }) else {
            return .unavailable
        }
        var speak = false, connecting = false, stateButtons = 0, idleValues = 0, otherValues = 0
        var visited = 0
        func walk(_ e: AXUIElement, _ depth: Int) {
            visited += 1
            guard depth <= 12, visited <= 200 else { return }
            if (attr(e, kAXRoleAttribute) as? String) == kAXButtonRole {
                switch attr(e, kAXDescriptionAttribute) as? String {
                case "Speak to Skydive": speak = true
                case "Cancel voice connection": connecting = true
                case "Expand voice input", "Mute microphone":
                    stateButtons += 1
                    let value = ((attr(e, kAXValueAttribute) as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    if value.lowercased() == idleWord { idleValues += 1 } else { otherValues += 1 }
                default: break
                }
            }
            for child in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth + 1) }
        }
        walk(launcher, 0)
        if stateButtons > 0 { return otherValues > 0 ? .working : .listeningIdle }
        if connecting { return .connecting }
        if speak { return .notListening }
        return .unavailable
    }
}

struct Observation {
    var skydive: NSRunningApplication?
    var captureActive = false
    var listeningWindow = false     // informational only: layer 106 appears in some listening states, not all
    var overlay: CGRect?            // CG global coords (top-left origin)
    var idle: TimeInterval = 0      // keyboard/mouse idle: used only when the panel can't be read
    var panel = PanelState.unavailable
    var panelReadable: Bool { panel != .unavailable }
    // Listening comes from Skydive's panel when it can be read. Otherwise it falls back
    // to "replayd is capturing the mic while Skydive runs", which another screen
    // recorder could also trigger; see docs/friday-app.md.
    var listening: Bool {
        guard skydive != nil else { return false }
        switch panel {
        case .listeningIdle, .working: return true
        case .notListening, .connecting: return false
        case .unavailable: return captureActive
        }
    }
}

enum Detector {
    static func audioString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func audioUInt32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : 0
    }

    /// True when a process with this bundle ID is capturing audio input.
    static func capturingInput(bundleID: String) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { id in
            audioString(id, kAudioProcessPropertyBundleID) == bundleID
                && audioUInt32(id, kAudioProcessPropertyIsRunningInput) != 0
        }
    }

    static func observe(_ s: Settings) -> Observation {
        var o = Observation()
        o.skydive = NSRunningApplication.runningApplications(withBundleIdentifier: s.skydiveBundleID).first
        // Seconds since any input, including synthetic input such as Skydive
        // driving the mouse, so a busy Skydive task never looks idle.
        o.idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard let app = o.skydive else { return o }
        o.captureActive = capturingInput(bundleID: s.captureBundleID)
        o.panel = s.usePanel ? PanelReader.read(pid: app.processIdentifier) : .unavailable
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        var best: (CGRect, CGFloat)?
        for w in windows where (w[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier {
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else { continue }
            if layer == s.listeningLayer { o.listeningWindow = true }
            let area = rect.width * rect.height
            if s.overlayLayers.contains(layer), area < 250_000, area < (best?.1 ?? .infinity) {
                best = (rect, area)
            }
        }
        o.overlay = best?.0
        return o
    }
}

// MARK: - Stopping Skydive (documented: Esc twice within one second)

enum StopResult: String { case stopped, notTrusted, focusRefused, focusMoved, stillListening, notListening }

enum Stopper {
    static func trusted() -> Bool { AXIsProcessTrusted() }   // never prompts

    static func pressEscape() {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap)
        }
    }

    static func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    static func stop(_ s: Settings) -> StopResult {
        guard trusted() else { return .notTrusted }
        guard Detector.observe(s).listening, let app = Detector.observe(s).skydive else { return .notListening }
        let pid = app.processIdentifier
        let previous = NSWorkspace.shared.frontmostApplication
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

        _ = app.activate(options: [])
        var waited = 0.0
        while !front() && waited < 1.0 { wait(0.05); waited += 0.05 }
        guard front() else { return .focusRefused }

        // Re-check focus before each key so Esc can never land in another app.
        guard front() else { return .focusMoved }
        pressEscape()
        wait(0.25)
        guard front() else { return .focusMoved }
        pressEscape()

        var result = StopResult.stillListening
        for _ in 0..<12 {           // up to ~3 s for the capture to end
            wait(0.25)
            if !Detector.observe(s).listening { result = .stopped; break }
        }
        if let p = previous, p.processIdentifier != pid, p.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            _ = p.activate(options: [])
        }
        return result
    }
}

// MARK: - Reminder panel

final class ReminderPanel: NSPanel {
    let symbol = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    let primary = NSButton()
    let secondary = NSButton()
    var onPrimary: () -> Void = {}
    var onSecondary: () -> Void = {}

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 104),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: 107)   // above Skydive's overlay layers
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        alphaValue = 0

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 0.5
        blur.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        contentView = blur

        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
            .applying(.init(paletteColors: [NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1)]))
        symbol.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Listening")?
            .withSymbolConfiguration(config)
        symbol.addSymbolEffect(.variableColor.iterative, options: .repeating)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = 2
        detailLabel.preferredMaxLayoutWidth = 252

        for (b, sel, key) in [(primary, #selector(tapPrimary), "\r"), (secondary, #selector(tapSecondary), "")] {
            b.bezelStyle = .push
            b.controlSize = .small
            b.target = self
            b.action = sel
            b.keyEquivalent = key
        }

        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let top = NSStackView(views: [symbol, text])
        top.alignment = .top
        top.spacing = 10
        let buttons = NSStackView(views: [NSView(), secondary, primary])
        buttons.spacing = 8
        let stack = NSStackView(views: [top, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            stack.topAnchor.constraint(equalTo: blur.topAnchor),
            stack.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            symbol.widthAnchor.constraint(equalToConstant: 22),
        ])
    }

    override var canBecomeKey: Bool { true }
    @objc func tapPrimary() { onPrimary() }
    @objc func tapSecondary() { onSecondary() }

    func configure(title t: String, detail d: String, primary p: String?, secondary s: String?) {
        titleLabel.stringValue = t
        detailLabel.stringValue = d
        primary.title = p ?? ""; primary.isHidden = p == nil
        secondary.title = s ?? ""; secondary.isHidden = s == nil
        contentView?.layoutSubtreeIfNeeded()
        setContentSize(contentView?.fittingSize ?? frame.size)
    }

    /// Place beside Skydive's overlay (CG coords), else top-right of the main screen.
    func place(near overlay: CGRect?) {
        let size = frame.size
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let gap: CGFloat = 10
        var origin: NSPoint
        if let o = overlay {
            // CG (top-left origin, y down) -> Cocoa (bottom-left origin, y up).
            let cocoa = NSRect(x: o.minX, y: primaryHeight - o.maxY, width: o.width, height: o.height)
            let screen = NSScreen.screens.first { $0.frame.intersects(cocoa) } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? cocoa
            origin = NSPoint(x: cocoa.midX - size.width / 2, y: cocoa.minY - gap - size.height)   // below
            if origin.y < visible.minY { origin.y = cocoa.maxY + gap }                           // else above
            origin.x = min(max(origin.x, visible.minX + gap), visible.maxX - size.width - gap)
            origin.y = min(max(origin.y, visible.minY + gap), visible.maxY - size.height - gap)
        } else {
            let visible = NSScreen.main?.visibleFrame ?? .zero
            origin = NSPoint(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16)
        }
        setFrameOrigin(origin)
    }

    func present() {
        guard alphaValue < 1 else { return }
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.35; animator().alphaValue = 1 }
    }

    func dismiss() {
        guard isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; animator().alphaValue = 0 }) { [weak self] in
            self?.orderOut(nil)
        }
    }
}

// MARK: - Controller

final class Friday: NSObject, NSMenuDelegate {
    var s: Settings
    let panel = ReminderPanel()
    var timer: Timer?
    var episodeStart: Date?          // when the current idle-while-listening stretch was first seen
    var snoozedUntil = Date.distantPast
    var spokeThisEpisode = false
    var attemptedStop = false
    var countdownStart: Date?
    var lastState = ""
    var statusItem: NSStatusItem?
    lazy var voice = VoiceOut(command: s.speakCommand)
    let badge = SpeakingBadge()
    lazy var speakBar = SpeakBar { [weak self] text in self?.voice.say(text, maxChars: 2000) }
    var lastObservation = Observation()
    let wakeController = Wake()
    var greetedThisStart = false

    init(_ s: Settings) {
        self.s = s
        super.init()
        panel.onPrimary = { [weak self] in self?.stopNow(auto: false) }
        panel.onSecondary = { [weak self] in
            guard let self else { return }
            if Date() < self.resultUntil { self.resultUntil = .distantPast; self.panel.dismiss() } else { self.keepListening() }
        }
    }

    func start() {
        setUpStatusItem()
        wakeController.start()
        prepareGreetings()
        voice.onChange = { [weak self] speaking, waiting in
            guard let self else { return }
            self.badge.update(speaking: speaking, waiting: waiting, position: self.speakBar.position)
        }
        Hotkeys.shared.register(speak: { [weak self] in self?.speakBar.toggle() },
                                stop: { [weak self] in self?.voice.stop() })
        Log.write("friday started remind=\(Int(s.remindAfter))s autoStop=\(s.autoStop) stop=\(Int(s.stopAfter))s accessibility=\(Stopper.trusted())")
        timer = Timer.scheduledTimer(withTimeInterval: s.poll, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    var activeSince: Date?           // user activity seen while the reminder is up
    var resultUntil = Date.distantPast  // keep a stop result on screen until then
    let activeGrace: TimeInterval = 30

    func resetEpisode(_ reason: String = "") {
        if episodeStart != nil { Log.write("reminder closed" + (reason.isEmpty ? "" : ": \(reason)")) }
        episodeStart = nil; spokeThisEpisode = false; attemptedStop = false
        countdownStart = nil; activeSince = nil
        if Date() >= resultUntil { panel.dismiss() }
    }

    var lastSkydiveActivity: Date?   // last time Skydive's panel showed it working (or listening began)
    var lastPanel = PanelState.unavailable

    func tick() {
        let o = Detector.observe(s)
        lastObservation = o
        updateStatusIcon(o)
        let now = Date()
        guard s.enabled else { lastSkydiveActivity = nil; resetEpisode("monitoring paused"); return }
        let state = "skydive=\(o.skydive != nil) panel=\(o.panel.rawValue) capture=\(o.captureActive)"
        if state != lastState { Log.write("state \(state)"); lastState = state }

        if now < resultUntil { return }          // a stop result is showing
        greetIfStarting(o)
        guard o.listening else { lastSkydiveActivity = nil; resetEpisode(); return }

        // Idle clock. With the panel readable: time since Skydive last worked (your own
        // keyboard and mouse use doesn't count). Without it: keyboard/mouse idle, as before.
        let usingPanel = o.panelReadable
        if lastSkydiveActivity == nil || o.panel == .working { lastSkydiveActivity = now }
        if usingPanel != (lastPanel != .unavailable) {
            Log.write(usingPanel ? "idle source: Skydive panel" : "idle source: keyboard/mouse (panel unreadable)")
        }
        lastPanel = o.panel
        let idle = usingPanel ? now.timeIntervalSince(lastSkydiveActivity!) : o.idle

        guard now >= snoozedUntil else { resetEpisode(); return }

        let showing = episodeStart != nil
        if usingPanel {
            if showing && o.panel == .working {
                resetEpisode("Skydive is working")
                return
            }
            guard showing || idle >= s.remindAfter else { return }
            if !showing { episodeStart = now; Log.write("reminder shown skydiveIdle=\(Int(idle))s") }
        } else {
            let userActive = o.idle < s.remindAfter
            if !showing {
                guard !userActive else { return }
                episodeStart = now
                Log.write("reminder shown idle=\(Int(o.idle))s (keyboard/mouse fallback)")
            } else if userActive {
                // Keep the reminder so it can be acted on; fade after a stretch of ignoring it.
                if countdownStart != nil { countdownStart = nil; Log.write("auto-stop countdown cancelled: user active") }
                if panel.frame.contains(NSEvent.mouseLocation) || activeSince == nil { activeSince = now }
                if now.timeIntervalSince(activeSince!) >= activeGrace {
                    Log.write("reminder faded: user active \(Int(activeGrace))s without using it")
                    resetEpisode()
                    return
                }
            } else {
                activeSince = nil
            }
        }

        let minutes = Int(idle / 60)
        let idleText = minutes >= 1 ? "\(minutes) min" : "\(Int(idle)) s"
        var detail = usingPanel
            ? "No Skydive activity for \(idleText). Listening time counts toward your usage, even in silence."
            : "Idle for \(idleText). Listening time counts toward your usage, even in silence. (Skydive's panel can't be read, so this uses keyboard and mouse idle.)"
        let canStop = Stopper.trusted()
        // Auto-stop is for the walk-away case: Skydive idle AND nobody at the Mac. Requiring
        // keyboard/mouse idle too also avoids the known failure where typing lands in
        // Skydive's composer and swallows an Esc.
        let userAway = o.idle >= s.stopAfter
        let quietNow = (usingPanel ? o.panel == .listeningIdle : true) && userAway

        if s.autoStop && canStop && !attemptedStop && quietNow && idle >= s.stopAfter {
            if countdownStart == nil { countdownStart = now; Log.write("auto-stop countdown started") }
            let remaining = max(0, s.countdown - now.timeIntervalSince(countdownStart!))
            detail = "No Skydive activity for \(idleText). I'll stop Skydive in \(Int(remaining.rounded())) s unless you'd rather I didn't."
            if remaining <= 0 { stopNow(auto: true); return }
        } else {
            if countdownStart != nil { countdownStart = nil; Log.write("auto-stop countdown cancelled") }
            if !canStop {
                detail += s.autoStop
                    ? " Stopping and auto-stop need Accessibility permission."
                    : " The Stop button needs Accessibility permission."
            }
        }

        panel.configure(title: "Skydive is still listening",
                        detail: detail,
                        primary: canStop ? "Stop Skydive" : nil,
                        secondary: "Keep listening")
        panel.place(near: o.overlay)
        panel.present()

        if s.speak && !spokeThisEpisode {
            spokeThisEpisode = true
            speak("Skydive is still listening, sir.")
        }
    }

    func speak(_ line: String) { voice.say(line) }

    /// Greets once per Skydive start, while Skydive is still connecting: its microphone
    /// isn't open yet, so the greeting finishes before Skydive can hear (and react to) it.
    func greetIfStarting(_ o: Observation) {
        if o.panel == .notListening { greetedThisStart = false; return }
        guard s.greet, o.panel == .connecting, !greetedThisStart else { return }
        greetedThisStart = true
        let (key, line) = greetingNow()
        let cached = greetingFile(key)
        if FileManager.default.fileExists(atPath: cached.path) {
            Log.write("greeting (saved audio)")
            voice.play(cached)          // instant: finishes before Skydive's mic opens
        } else {
            Log.write("greeting (live)")
            voice.say(line)
            prepareGreetings()
        }
    }

    func greetingNow() -> (String, String) {
        let hour = Calendar.current.component(.hour, from: Date())
        let part = hour < 12 ? "morning" : hour < 18 ? "afternoon" : "evening"
        return (part, "Good \(part), sir.")
    }

    /// Saved greeting audio, per voice and time of day, in ~/Library/Caches/Friday.
    func greetingFile(_ part: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Friday", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("greeting-\(currentVoice())-\(part).wav")
    }

    /// Renders any missing greetings in the background (local neural voice).
    func prepareGreetings() {
        guard FileManager.default.isExecutableFile(atPath: s.speakCommand) else { return }
        let missing = ["morning", "afternoon", "evening"].filter { !FileManager.default.fileExists(atPath: greetingFile($0).path) }
        guard !missing.isEmpty else { return }
        let command = s.speakCommand
        let jobs = missing.map { ($0, greetingFile($0)) }
        DispatchQueue.global(qos: .utility).async {
            for (part, url) in jobs {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: command)
                p.arguments = ["render", "--out", url.path, "Good \(part), sir."]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run(); p.waitUntilExit()
            }
            Log.write("greetings saved (\(jobs.count))")
        }
    }

    func keepListening() {
        snoozedUntil = Date().addingTimeInterval(s.snooze)
        Log.write("kept listening; snoozed \(Int(s.snooze))s")
        resetEpisode()
    }

    func stopNow(auto: Bool) {
        attemptedStop = true
        countdownStart = nil
        panel.dismiss()
        let result = Stopper.stop(s)
        Log.write("\(auto ? "auto" : "manual") stop -> \(result.rawValue)")
        switch result {
        case .stopped, .notListening:
            panel.configure(title: "Skydive stopped", detail: "Listening has ended. Start it again whenever you need it.", primary: nil, secondary: nil)
        case .notTrusted:
            panel.configure(title: "Can't stop Skydive", detail: "Friday needs Accessibility permission. Turn on Friday in System Settings → Privacy & Security → Accessibility.", primary: nil, secondary: "OK")
        default:
            panel.configure(title: "Skydive may still be listening", detail: "I couldn't confirm the stop (\(result.rawValue)). Select the waveform to stop listening.", primary: nil, secondary: "OK")
        }
        panel.place(near: Detector.observe(s).overlay)
        panel.present()
        resultUntil = Date().addingTimeInterval(6)
        episodeStart = nil; activeSince = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.panel.dismiss() }
    }
}

// MARK: - Friday voice output and speak bar

/// Speaks through the project's voice engine (bin/friday-voice: local neural voice, warm
/// and streaming), one utterance at a time. Local only: never passes --cloud.
final class VoiceOut {
    /// One spoken item: text through the engine, or a saved audio file.
    enum Item { case text(String, Int), file(URL) }

    let command: String
    private var current: Process?
    private var queue: [Item] = []
    private(set) var lastText: String?
    /// Called on the main thread whenever speaking starts/stops or the queue changes.
    var onChange: ((_ speaking: Bool, _ waiting: Int) -> Void)?
    var isSpeaking: Bool { current != nil || !queue.isEmpty }
    var waiting: Int { queue.count }

    init(command: String) { self.command = command }

    /// Queues the text. It plays after anything already speaking finishes, so replies never
    /// talk over each other or cut each other off.
    func say(_ text: String, maxChars: Int = 0) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lastText = t
        enqueue(.text(t, maxChars))
    }

    /// Queues a saved audio file (the greeting).
    func play(_ file: URL) { enqueue(.file(file)) }

    /// Silences everything: the current item and anything waiting.
    func stop() {
        let dropped = queue.count
        queue.removeAll()
        if let p = current {
            current = nil
            if p.isRunning { p.terminate() }   // the engine stops its player and the voice generator
        }
        if dropped > 0 { Log.write("stopped speaking; dropped \(dropped) waiting") }
        notify()
    }

    private func enqueue(_ item: Item) {
        queue.append(item)
        if current == nil { next() } else {
            Log.write("queued (\(queue.count) waiting)")
            notify()
        }
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { notify(); return }
        let item = queue.removeFirst()
        let p = Process()
        switch item {
        case .text(let t, let maxChars):
            if FileManager.default.isExecutableFile(atPath: command) {
                p.executableURL = URL(fileURLWithPath: command)
                p.arguments = ["say"] + (maxChars > 0 ? ["--max-chars", String(maxChars)] : []) + ["--", t]
            } else {
                // Project drive not mounted: built-in British voice, directly.
                p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                p.arguments = ["-v", "Daniel", "-r", "180", t]
            }
            Log.write("speaking (\(t.count) chars)")
        case .file(let url):
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            p.arguments = [url.path]
        }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.current === proc else { return }
                self.current = nil
                self.next()
            }
        }
        do { try p.run(); current = p }
        catch { Log.write("speak failed: \(error.localizedDescription)"); current = nil; next(); return }
        notify()
    }

    private func notify() {
        let speaking = isSpeaking, waiting = queue.count
        DispatchQueue.main.async { self.onChange?(speaking, waiting) }
    }
}

/// "Friday speaking…" badge shown in the speak bar's corner while Friday talks, so you and
/// Skydive can see when it's finished. Ignores the mouse; never takes focus.
final class SpeakingBadge: NSPanel {
    let label = NSTextField(labelWithString: "Friday speaking…")

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 190, height: 30),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        setAccessibilityLabel("Friday speaking")

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 15
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        contentView = blur
        let icon = NSImageView(image: NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1)
        icon.addSymbolEffect(.variableColor.iterative, options: .repeating)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        let row = NSStackView(views: [icon, label])
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            row.topAnchor.constraint(equalTo: blur.topAnchor),
            row.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
    }

    func update(speaking: Bool, waiting: Int, position: String) {
        guard speaking, position != "hidden" else { orderOut(nil); return }
        label.stringValue = waiting > 0 ? "Friday speaking… (\(waiting) more)" : "Friday speaking…"
        label.setAccessibilityLabel(label.stringValue)
        contentView?.layoutSubtreeIfNeeded()
        setContentSize(contentView?.fittingSize ?? frame.size)
        if let v = NSScreen.main?.visibleFrame {
            let m: CGFloat = 14
            switch position {
            // Just above where the speak bar appears, so both can be seen at once.
            case "bottomRight": setFrameOrigin(NSPoint(x: v.maxX - frame.width - m, y: v.minY + m + 52))
            case "topCenter": setFrameOrigin(NSPoint(x: v.midX - frame.width / 2, y: v.maxY - frame.height - 112))
            default: setFrameOrigin(NSPoint(x: v.minX + m, y: v.minY + m + 52))
            }
        }
        orderFrontRegardless()
    }
}

/// A small bar that appears only when summoned (⌃⌥J or the menu), takes the text to speak,
/// and disappears on Return. It never activates the app, so focus returns to whatever was
/// in front. Labelled for accessibility so Skydive can find and use it.
final class SpeakBar: NSPanel, NSTextFieldDelegate {
    let field = NSTextField()
    let onSpeak: (String) -> Void

    init(onSpeak: @escaping (String) -> Void) {
        self.onSpeak = onSpeak
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 44),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        title = "Friday Speak"
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        setAccessibilityLabel("Friday Speak")

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 12
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        contentView = blur

        let icon = NSImageView(image: NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1)
        field.placeholderString = "Friday: type, Return to speak"
        field.font = .systemFont(ofSize: 13)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 2
        field.delegate = self
        field.target = self
        field.action = #selector(submit)   // accessibility "confirm" also speaks
        field.setAccessibilityLabel("Message to speak")
        field.setAccessibilityIdentifier("friday-speak-message")

        let row = NSStackView(views: [icon, field])
        row.spacing = 10
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            row.topAnchor.constraint(equalTo: blur.topAnchor),
            row.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    /// Where the bar appears: a corner by default, so it isn't over your work.
    /// "hidden" keeps it invisible but still taking typing (experimental: Skydive can't see it).
    static let positions: [(id: String, title: String)] = [
        ("bottomLeft", "Bottom Left"), ("bottomRight", "Bottom Right"),
        ("topCenter", "Top Center"), ("hidden", "Hidden (experimental)"),
    ]
    var position = UserDefaults.standard.string(forKey: "speakBarPosition") ?? "bottomLeft"

    override var canBecomeKey: Bool { true }

    var idleTimer: Timer?

    func show() {
        if isVisible { makeKey(); makeFirstResponder(field); return }   // already open: just refocus
        field.stringValue = ""
        if let v = NSScreen.main?.visibleFrame {
            let m: CGFloat = 14
            switch position {
            case "bottomRight": setFrameOrigin(NSPoint(x: v.maxX - frame.width - m, y: v.minY + m))
            case "topCenter": setFrameOrigin(NSPoint(x: v.midX - frame.width / 2, y: v.maxY - frame.height - 60))
            default: setFrameOrigin(NSPoint(x: v.minX + m, y: v.minY + m))   // bottomLeft, hidden
            }
        }
        alphaValue = position == "hidden" ? 0 : 1
        Log.write("speak bar opened (front app: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))")
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(field)
        armIdleClose()
    }

    /// Closes the bar if it sits open with nothing typed, so it never lingers over your work.
    func armIdleClose() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            guard let self, self.isVisible else { return }
            if self.field.stringValue.isEmpty {
                Log.write("speak bar closed: nothing typed for 20 s")
                self.hide()
            } else {
                self.armIdleClose()   // still being typed into: check again later
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) { armIdleClose() }

    @objc func submit() {
        let text = field.stringValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Log.write("speak bar submitted (\(text.count) chars)")
        field.stringValue = ""
        hide()
        onSpeak(text)
    }

    func hide() { idleTimer?.invalidate(); orderOut(nil) }
    func toggle() { isVisible ? hide() : show() }

    // Return speaks (Shift-Return would add a line, not needed for speech); Esc closes.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { submit(); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            Log.write("speak bar closed without speaking (\(field.stringValue.count) chars typed)")
            hide(); return true
        }
        return false
    }
}

/// System-wide hotkeys via the Carbon hotkey API (no extra permission needed):
/// ⌃⌥J opens the speak bar, ⌃⌥. stops speaking.
final class Hotkeys {
    static let shared = Hotkeys()
    private var actions: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef?] = []

    func register(speak: @escaping () -> Void, stop: @escaping () -> Void) {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async { Hotkeys.shared.actions[id.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
        add(1, UInt32(kVK_ANSI_J), speak)
        add(2, UInt32(kVK_ANSI_Period), stop)
    }

    private func add(_ id: UInt32, _ key: UInt32, _ action: @escaping () -> Void) {
        actions[id] = action
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(key, UInt32(controlKey | optionKey),
                                         EventHotKeyID(signature: OSType(0x4A525653), id: id),  // 'JRVS'
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr { Log.write("hotkey \(id) not registered (\(status)); is it used by another app?") }
        refs.append(ref)
    }
}

// MARK: - Menu bar

extension Friday {
    func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        updateStatusIcon(Observation())
    }

    /// Plain-language state for the menu and tooltip. Never includes Skydive's task text.
    func describe(_ o: Observation) -> String {
        guard o.skydive != nil else { return "Skydive isn't running" }
        switch o.panel {
        case .working: return "Skydive is working"
        case .connecting: return "Skydive is connecting"
        case .notListening: return "Skydive isn't listening"
        case .listeningIdle, .unavailable:
            guard o.listening else { return "Skydive isn't listening" }
            if let last = lastSkydiveActivity, o.panelReadable {
                let mins = Int(Date().timeIntervalSince(last) / 60)
                return mins >= 1 ? "Skydive is listening · idle \(mins) min" : "Skydive is listening"
            }
            return "Skydive is listening"
        }
    }

    func updateStatusIcon(_ o: Observation) {
        guard let button = statusItem?.button else { return }
        let name: String
        if !s.enabled { name = "waveform.slash" }
        else if o.listening { name = o.panel == .working ? "waveform.badge.magnifyingglass" : "waveform.circle.fill" }
        else { name = "waveform.circle" }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Friday")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Friday")
        image?.isTemplate = true
        button.image = image
        button.toolTip = "Friday — " + (s.enabled ? describe(o) : "paused")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let o = Detector.observe(s)
        func info(_ title: String) {
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i)
        }
        func action(_ title: String, _ sel: Selector, on: Bool? = nil, enabled: Bool = true, tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self; i.isEnabled = enabled; i.tag = tag
            if let on { i.state = on ? .on : .off }
            return i
        }

        info(s.enabled ? describe(o) : "Monitoring paused")
        wakeController.addControls(to: menu)
        if s.enabled && o.listening && !o.panelReadable {
            info("Panel unreadable: using keyboard/mouse idle")
        }
        let trusted = Stopper.trusted()
        if !trusted {
            info("Needs Accessibility permission")
            menu.addItem(action("Open Accessibility Settings…", #selector(openAccessibility)))
        }
        menu.addItem(action("Stop Skydive Now", #selector(stopFromMenu), enabled: trusted && o.listening))
        menu.addItem(.separator())

        // Friday speaks: the speak bar (also ⌃⌥J) and playback controls.
        let speakItem = action("Speak Text…", #selector(openSpeakBar))
        speakItem.keyEquivalent = "j"; speakItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(speakItem)
        let stopSpeak = action("Stop Speaking", #selector(stopSpeaking), enabled: voice.isSpeaking)
        stopSpeak.keyEquivalent = "."; stopSpeak.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(stopSpeak)
        menu.addItem(action("Replay Last", #selector(replayLast), enabled: voice.lastText != nil))
        let posMenu = NSMenu()
        for p in SpeakBar.positions {
            let i = action(p.title, #selector(setBarPosition(_:)), on: speakBar.position == p.id)
            i.representedObject = p.id
            posMenu.addItem(i)
        }
        let posItem = NSMenuItem(title: "Speak Bar Position", action: nil, keyEquivalent: "")
        posItem.submenu = posMenu
        menu.addItem(posItem)
        menu.addItem(.separator())

        menu.addItem(action(s.enabled ? "暂停闲置提醒" : "恢复闲置提醒", #selector(toggleEnabled)))

        let remind = NSMenu()
        for m in [1, 3, 5, 10, 15, 30] {
            remind.addItem(action("\(m) min", #selector(setRemind(_:)), on: Int(s.remindAfter) == m * 60, tag: m))
        }
        let remindItem = NSMenuItem(title: "Remind After", action: nil, keyEquivalent: "")
        remindItem.submenu = remind
        menu.addItem(remindItem)

        menu.addItem(action("Auto-Stop When I'm Away", #selector(toggleAutoStop), on: s.autoStop))
        let stopMenu = NSMenu()
        for m in [5, 10, 15, 20, 30, 60] where Double(m * 60) >= s.remindAfter {
            stopMenu.addItem(action("\(m) min", #selector(setStopAfter(_:)), on: Int(s.stopAfter) == m * 60, tag: m))
        }
        let stopItem = NSMenuItem(title: "Auto-Stop After", action: nil, keyEquivalent: "")
        stopItem.submenu = stopMenu
        stopItem.isEnabled = s.autoStop
        menu.addItem(stopItem)

        menu.addItem(action("Speak Reminder", #selector(toggleSpeak), on: s.speak))
        menu.addItem(action("Greet When Skydive Starts", #selector(toggleGreet), on: s.greet))

        // Friday Voice: shared with Friday Speaker through the voice engine.
        let voices = NSMenu()
        let engineReady = FileManager.default.isExecutableFile(atPath: s.speakCommand)
        let current = currentVoice()
        for (id, title) in [("bm_george", "George (default)"), ("bm_daniel", "Daniel")] {
            let i = action(title, #selector(setVoice(_:)), on: current == id, enabled: engineReady)
            i.representedObject = id
            voices.addItem(i)
        }
        voices.addItem(.separator())
        voices.addItem(action("Play Sample", #selector(playSample), enabled: engineReady))
        let voiceItem = NSMenuItem(title: "Friday Voice", action: nil, keyEquivalent: "")
        voiceItem.submenu = voices
        menu.addItem(voiceItem)
        menu.addItem(.separator())

        menu.addItem(action("Show Log", #selector(showLog)))
        menu.addItem(.separator())
        menu.addItem(action("退出 Friday", #selector(quit)))
    }

    func save(_ key: String, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key)
        Log.write("setting \(key)=\(value)")
    }

    @objc func toggleEnabled() {
        s.enabled.toggle(); save("enabled", s.enabled)
        if s.enabled { snoozedUntil = .distantPast }
        tick()
    }
    @objc func setRemind(_ sender: NSMenuItem) {
        s.remindAfter = TimeInterval(sender.tag * 60); save("remindAfter", s.remindAfter)
        if s.stopAfter < s.remindAfter { s.stopAfter = s.remindAfter; save("stopAfter", s.stopAfter) }
    }
    @objc func toggleAutoStop() { s.autoStop.toggle(); save("autoStop", s.autoStop); countdownStart = nil }
    @objc func setStopAfter(_ sender: NSMenuItem) {
        s.stopAfter = max(TimeInterval(sender.tag * 60), s.remindAfter); save("stopAfter", s.stopAfter)
    }
    @objc func toggleSpeak() { s.speak.toggle(); save("speak", s.speak) }
    @objc func toggleGreet() { s.greet.toggle(); save("greet", s.greet) }
    @objc func openSpeakBar() { speakBar.show() }
    @objc func setBarPosition(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        speakBar.position = id
        save("speakBarPosition", id)
    }
    @objc func stopSpeaking() { voice.stop() }
    @objc func replayLast() { if let t = voice.lastText { voice.say(t, maxChars: 2000) } }

    /// The voice picked for the engine (project .state/neural-voice), default George.
    func currentVoice() -> String {
        let project = URL(fileURLWithPath: s.speakCommand).deletingLastPathComponent().deletingLastPathComponent()
        let file = project.appendingPathComponent(".state/neural-voice")
        let picked = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return picked.isEmpty ? "bm_george" : picked
    }
    func runEngine(_ args: [String], wait: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: s.speakCommand)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); if wait { p.waitUntilExit() } } catch { Log.write("voice engine failed: \(error.localizedDescription)") }
    }
    @objc func setVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        runEngine(["voice", id == "bm_george" ? "default" : id], wait: true)
        Log.write("friday voice=\(id)")
        prepareGreetings()
    }
    @objc func playSample() {
        let name = currentVoice() == "bm_daniel" ? "Daniel" : "George"
        voice.say("Good evening, sir. This is \(name), at your service.")
    }
    @objc func stopFromMenu() { stopNow(auto: false) }
    @objc func openAccessibility() {
        // Opens the settings page only; the user decides whether to switch the app on.
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc func showLog() { NSWorkspace.shared.open(Log.url) }
    @objc func quit() { wakeController.stop(); Log.write("friday quit from menu"); NSApp.terminate(nil) }
}

// MARK: - Local voice controls
import Cocoa
import Speech
import AVFoundation
import ApplicationServices

// No audio, screen text or transcripts are written to disk.
enum Intent { case wake, mute, other }
func intent(_ s:String)->Intent {
    let t=s.lowercased().filter{$0.isLetter}
    if ["休息一下","休息一下吧","休息一会","goquiet"].contains(where:t.hasSuffix) { return .mute }
    return ["skydive","skydiveplease","斯凯戴夫"].contains(where:t.hasSuffix) ? .wake : .other
}
struct Silence {
    var last:Double?
    mutating func update(_ active:Bool,_ now:Double,voice:Bool=false)->Bool {
        if !active {last=nil;return false}
        if voice || last == nil {last=now}
        return now - (last ?? now) >= 300
    }
}
private let bid="com.openai.sky.dive"
func attr(_ e:AXUIElement,_ k:String)->AnyObject? {
    var v:AnyObject?
    return AXUIElementCopyAttributeValue(e,k as CFString,&v) == .success ? v:nil
}
struct Panel {
    var buttons=[String:AXUIElement]()
    var visible=false
    var running=false
    var mute:AXUIElement? {buttons["Mute microphone"] ?? buttons["静音麦克风"] ?? buttons["将麦克风静音"]}
    var expand:AXUIElement? {buttons["Expand voice input"] ?? buttons["展开语音输入"]}
    var start:AXUIElement? {buttons["Unmute microphone"] ?? buttons["Speak to Skydive"] ?? buttons["取消麦克风静音"] ?? buttons["与 Skydive 对话"]}
    var active:Bool {start == nil && (mute != nil || expand != nil)}
    init(){
        guard AXIsProcessTrusted(),let app=NSRunningApplication.runningApplications(withBundleIdentifier:bid).first else{return}
        running=true
        let a=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(a,0.2)
        var count=0
        func read(_ e:AXUIElement,_ depth:Int){
            count+=1
            guard depth<14,count<220 else{return}
            if attr(e,kAXRoleAttribute) as? String == kAXButtonRole,
               let name=attr(e,kAXDescriptionAttribute) as? String {
                buttons[name]=e
            }
            for child in attr(e,kAXChildrenAttribute) as? [AXUIElement] ?? [] {read(child,depth+1)}
        }
        for w in attr(a,kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            let t=attr(w,kAXTitleAttribute) as? String ?? ""
            if ["Skydive Launcher","Skydive 启动器"].contains(t) {visible=true;read(w,0)}
        }
    }
}
func press(_ button:AXUIElement?) {
    if let b=button {_ = AXUIElementPerformAction(b,kAXPressAction as CFString)}
}
final class Wake:NSObject {
    let status=NSMenuItem(title:"准备中",action:nil,keyEquivalent:"")
    let toggle=NSMenuItem(title:"暂停本地麦克风",action:#selector(pause),keyEquivalent:"")
    let engine=AVAudioEngine()
    var recognizer:SFSpeechRecognizer?
    var task:SFSpeechRecognitionTask?
    var generation=0, failures=0
    var paused=false,active=false,tapped=false
    var silence=Silence()
    var now:Double {ProcessInfo.processInfo.systemUptime}
    var nextTry=0.0,started=0.0,guardUntil=0.0
    var lastText="",errorText=""
    var pending:Int=0
    var until=0.0
    var expanded=false
    var timer:Timer?
    func addControls(to menu:NSMenu) {
        menu.addItem(.separator())
        menu.addItem(status)
        toggle.target=self
        menu.addItem(toggle)
        for (label,sel) in [("唤醒 Skydive",#selector(wake)),("仅静音 Skydive",#selector(mute)),("检查权限并重试",#selector(permissions))] {
            let m=menu.addItem(withTitle:label,action:sel,keyEquivalent:"")
            m.target=self
        }
        menu.addItem(.separator())
    }
    func start() {
        paused=UserDefaults.standard.bool(forKey:"paused")
        if !paused {permissions()}
        timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in self?.tick()}
        if let t=timer { RunLoop.main.add(t,forMode:.common) }
    }
    @objc func permissions(){
        if !AXIsProcessTrusted(){
            let _=AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
        }
        AVCaptureDevice.requestAccess(for:.audio){ok in
            if ok {SFSpeechRecognizer.requestAuthorization{_ in }}
        }
        failures=0;nextTry=0
    }
    @objc func pause(){
        paused.toggle();UserDefaults.standard.set(paused,forKey:"paused")
        if paused {stop();pending=0;silence.last=nil} else {permissions()}
        tick()
    }

    func stop(){
        generation+=1
        if tapped {engine.inputNode.removeTap(onBus:0);tapped=false}
        engine.stop();task?.cancel();task=nil;recognizer=nil;lastText=""
    }
    func listen(){
        stop()
        let id=generation
        let langs=active ? ["zh-CN","en-US"]:["en-US","zh-CN"]
        guard let rec=langs.compactMap({SFSpeechRecognizer(locale:Locale(identifier:$0))}).first(where:{$0.supportsOnDeviceRecognition && $0.isAvailable}) else {
            errorText="离线识别不可用";nextTry=now+10;return
        }
        recognizer=rec
        let req=SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition=true;req.shouldReportPartialResults=true
        req.contextualStrings=active ? ["休息一下"]:["Sky Dive","Skydive"]
        let input=engine.inputNode,fmt=input.outputFormat(forBus:0)
        guard fmt.sampleRate>0,fmt.channelCount>0 else {errorText="无音频输入";nextTry=now+5;return}
        input.installTap(onBus:0,bufferSize:2048,format:fmt){buf,_ in req.append(buf)}
        tapped=true
        do {try engine.start()} catch {stop();errorText="麦克风启动失败";nextTry=now+5;return}
        started=now;errorText=""
        task=rec.recognitionTask(with:req){[weak self] result,error in
            DispatchQueue.main.async {
                guard let self=self,id==self.generation else{return}
                if let text=result?.bestTranscription.formattedString,!text.isEmpty,text != self.lastText {
                    self.lastText=text
                    self.failures=0
                    if self.active {self.silence.last=self.now}
                    if self.now>=self.guardUntil {
                        switch intent(text){
                        case .wake where !self.active:self.wake()
                        case .mute where self.active:self.mute()
                        default:break
                        }
                    }
                }
                if (error != nil || result?.isFinal==true) && self.generation==id {
                    if self.now-self.started<2 {self.failures+=1}else{self.failures=0}
                    self.stop();self.nextTry=self.now+(self.failures>2 ? 8:0)
                    if self.failures>2 {self.errorText="离线识别重试中"}
                }
            }
        }
    }
    @objc func wake(){
        guard AXIsProcessTrusted(),!paused else{return}
        let panel=Panel()
        guard panel.running || !NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex").isEmpty else {errorText="请先打开 ChatGPT";return}
        guard !panel.active,pending==0 else{return}
        pending=1;until=now+8;guardUntil=until
        if !panel.visible {
            // Use the documented default shortcut only on a deliberate wake request.
            for down in [true,false] {
                let event=CGEvent(keyboardEventSource:nil,virtualKey:49,keyDown:down)
                event?.flags = .maskControl;event?.post(tap:.cghidEventTap)
            }
        }
        respond(panel)
    }
    @objc func mute(){
        guard pending==0,AXIsProcessTrusted() else{return}
        pending = -1;expanded=false;until=now+6;guardUntil=until
        respond(Panel())
    }
    func respond(_ p:Panel){
        if pending==0{return}
        if pending>0 && p.active || pending<0 && p.start != nil {
            pending=0;errorText="";return
        }
        if now>=until {
            errorText=pending>0 ? "未确认唤醒，请检查快捷键":"未确认静音，请手动检查"
            pending=0;guardUntil=now+15;return
        }
        if pending==1,let b=p.start {pending=2;press(b)}
        if pending == -1 {
            if let b=p.mute {pending = -2;press(b)}
            else if !expanded,let b=p.expand {expanded=true;press(b)}
        }
    }
    func tick(){
        toggle.title=paused ? "恢复本地麦克风":"暂停本地麦克风"
        var why=""
        if paused {why="已暂停本地麦克风"}
        else if !AXIsProcessTrusted(){why="需要辅助功能权限"}
        else if AVCaptureDevice.authorizationStatus(for:.audio) != .authorized {why="需要麦克风权限"}
        else if SFSpeechRecognizer.authorizationStatus() != .authorized {why="需要语音识别权限"}
        if !why.isEmpty {if task != nil {stop()};status.title=why;return}
        let p=Panel();respond(p)
        if p.active != active {
            if p.active || p.start != nil {
                active=p.active;stop();nextTry=0;silence.last=nil
            }
        }
        if task != nil && (now-started>53 || !engine.isRunning) {stop()}
        if task==nil && now>=nextTry {listen()}
        if silence.update(active,now) && p.active && pending==0 && now>=guardUntil {mute()}
        let left=max(0,Int(300-(now-(silence.last ?? now))))
        status.title = !errorText.isEmpty ? errorText : active ? "无新语音 \(left) 秒后静音":"本机等待 Sky Dive"

    }
}

// MARK: - Entry
if CommandLine.arguments.contains("--test-wake"){
    var s=Silence()
    precondition(intent("Sky Dive!") == .wake && intent("Skydive") == .wake)
    precondition(intent("休息一下。") == .mute && intent("普通对话") == .other)
    precondition(!s.update(true,0) && !s.update(true,299) && s.update(true,300))
    precondition(!s.update(true,301,voice:true) && !s.update(true,600) && s.update(true,601))
    precondition(!s.update(false,602) && !s.update(true,1000))
    print("PASS");exit(0)
}


let (settings, mode) = Settings.parse(Array(CommandLine.arguments.dropFirst()))

switch mode {
case "status":
    let o = Detector.observe(settings)
    print("skydive running:     \(o.skydive.map { "yes (pid \($0.processIdentifier))" } ?? "no")")
    print("mic capture active:  \(o.captureActive) (\(settings.captureBundleID))")
    print("listening layer:     \(o.listeningWindow) (layer \(settings.listeningLayer), informational)")
    print("skydive panel:       \(o.panel.rawValue)\(o.panelReadable ? "" : settings.usePanel ? " (needs Accessibility and Skydive's launcher panel)" : " (disabled by --no-panel)")")
    print("=> listening:        \(o.listening) (from \(o.panelReadable ? "panel" : "mic capture fallback"))")
    print("idle source:         \(o.panelReadable ? "Skydive panel activity" : "keyboard/mouse fallback")")
    print("overlay anchor:      \(o.overlay.map { "\(Int($0.width))x\(Int($0.height)) at (\(Int($0.minX)), \(Int($0.minY)))" } ?? "none found")")
    print("idle:                \(Int(o.idle)) s")
    print("accessibility:       \(Stopper.trusted() ? "trusted" : "not granted")")
case "request-accessibility":
    // Shows macOS's own prompt, which adds Friday to System Settings → Accessibility.
    // The user switches it on there; nothing is granted here.
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(opts)
    print("accessibility: \(trusted ? "already granted" : "prompt shown; switch Friday on in System Settings")")
    Log.write("accessibility requested -> \(trusted)")
    RunLoop.current.run(until: Date().addingTimeInterval(2))
case "test-stop":
    let result = Stopper.stop(settings)
    print("stop result: \(result.rawValue)")
    Log.write("test-stop -> \(result.rawValue)")
    exit(result == .stopped ? 0 : 1)
default:
    let me = ProcessInfo.processInfo.processIdentifier
    if let id = Bundle.main.bundleIdentifier,
       NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me }) {
        Log.write("another Friday is already running; exiting")
        exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // no Dock icon, never steals focus on launch
    let friday = Friday(settings)
    friday.start()
    app.run()
}
