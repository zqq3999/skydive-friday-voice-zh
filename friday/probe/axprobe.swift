import AppKit
import ApplicationServices
// Read-only look at what Skydive exposes through the macOS accessibility interface.
//
// Usage: axprobe SECONDS > recordings/ax.log
//
// Every second it walks Skydive's accessibility tree (depth and node limits) and prints
// the tree only when it differs from the last one printed. It never performs actions,
// never sets attributes, never sends keys. Privacy: free text (AXValue of text elements)
// is recorded as its length only; labels of controls (title / description / help) are
// recorded, truncated to 40 characters. The menu bar is skipped (it lists recent files).

let secs = Double(CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("--") }) ?? "90") ?? 90
guard AXIsProcessTrusted() else { print("not trusted for Accessibility; nothing read"); exit(1) }
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first else {
    print("Skydive not running"); exit(1)
}
let root = AXUIElementCreateApplication(app.processIdentifier)
AXUIElementSetMessagingTimeout(root, 0.5)

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ name: String) -> String? {
    guard let s = attr(e, name) as? String, !s.isEmpty else { return nil }
    let clean = s.replacingOccurrences(of: "\n", with: " ")
    return clean.count > 40 ? String(clean.prefix(40)) + "…" : clean
}
let textRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXWebArea"]

var nodes = 0
func walk(_ e: AXUIElement, depth: Int, into out: inout [String]) {
    nodes += 1
    guard depth <= 25, nodes <= 1500 else { return }
    let role = str(e, kAXRoleAttribute) ?? "?"
    // Skip the menu bar entirely: it holds system menus such as Recent Items (personal file names).
    if role == "AXMenuBar" { out.append(String(repeating: "  ", count: depth) + "AXMenuBar (skipped)"); return }
    var parts = [String(repeating: "  ", count: depth) + role]
    if let s = str(e, kAXSubroleAttribute) { parts.append("sub=\(s)") }
    if let s = str(e, kAXIdentifierAttribute) { parts.append("id=\(s)") }
    if textRoles.contains(role) {
        if let v = attr(e, kAXValueAttribute) as? String { parts.append("text=\(v.count) chars") }
    } else {
        if let s = str(e, kAXTitleAttribute) { parts.append("title=\"\(s)\"") }
        if let s = str(e, kAXDescriptionAttribute) { parts.append("desc=\"\(s)\"") }
        if let s = str(e, kAXHelpAttribute) { parts.append("help=\"\(s)\"") }
        if let s = str(e, kAXRoleDescriptionAttribute) { parts.append("roledesc=\"\(s)\"") }
    }
    if !textRoles.contains(role), let v = attr(e, kAXValueAttribute) as? String {
        // Length only, plus whether it is the fixed UI word "Listening" (not user content).
        let isListening = v.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("listening")
        parts.append("value=\(v.count) chars\(isListening ? " [Listening]" : "")")
    }
    if textRoles.contains(role), let v = attr(e, kAXValueAttribute) as? String,
       v.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("listening") { parts.append("[Listening]") }
    if role == "AXUnknown" || CommandLine.arguments.contains("--attrs") {
        var names: CFArray?
        if AXUIElementCopyAttributeNames(e, &names) == .success, let n = names as? [String] {
            parts.append("attrs=\(n.filter { !["AXParent", "AXTopLevelUIElement", "AXWindow"].contains($0) }.joined(separator: ","))")
        }
    }
    if let en = attr(e, kAXEnabledAttribute) as? Bool, !en { parts.append("disabled") }
    if let busy = attr(e, "AXElementBusy") as? Bool, busy { parts.append("BUSY") }
    if let sizeVal = attr(e, kAXSizeAttribute), CFGetTypeID(sizeVal) == AXValueGetTypeID() {
        var size = CGSize.zero
        if AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) { parts.append("\(Int(size.width))x\(Int(size.height))") }
    }
    out.append(parts.joined(separator: " "))
    for child in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
        walk(child, depth: depth + 1, into: &out)
    }
}

func snapshot() -> [String] {
    nodes = 0
    var out: [String] = []
    walk(root, depth: 0, into: &out)
    if nodes > 1500 { out.append("(stopped at 1500 nodes)") }
    return out
}

print("axprobe: Skydive pid \(app.processIdentifier), \(Int(secs)) s, printing on change"); fflush(stdout)
let start = Date()
var last: [String] = []
while Date().timeIntervalSince(start) < secs {
    let snap = snapshot()
    if snap != last {
        print(String(format: "\n--- %.1fs: %d elements", Date().timeIntervalSince(start), snap.count))
        print(snap.joined(separator: "\n")); fflush(stdout)
        last = snap
    }
    RunLoop.current.run(until: Date().addingTimeInterval(1))
}
print(String(format: "\naxprobe done after %.0fs", Date().timeIntervalSince(start)))
