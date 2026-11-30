import AppKit
import ApplicationServices

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard AXIsProcessTrusted() else {
    stop("This runner has no existing Accessibility access to operate Device Hub. No access was requested.")
}
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else { stop("Expected a pose and the owned simulator name.") }
let requested = arguments[0]
let deviceName = arguments[1]
if requested == "preflight" { print("Standard Accessibility access is available."); exit(0) }

func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
    return result
}
func textValue(_ element: AXUIElement, _ key: String) -> String {
    value(element, key) as? String ?? ""
}
func button(in element: AXUIElement, label: String, depth: Int = 0) -> AXUIElement? {
    guard depth < 16, textValue(element, "AXSubrole") != "iOSContentGroup" else { return nil }
    if textValue(element, "AXRole") == "AXButton",
       [textValue(element, "AXDescription"), textValue(element, "AXTitle")].contains(label) {
        return element
    }
    for child in value(element, "AXChildren") as? [AXUIElement] ?? [] {
        if let match = button(in: child, label: label, depth: depth + 1) { return match }
    }
    return nil
}
guard ["Open", "Closed"].contains(requested) else { stop("Unknown pose.") }
guard arguments.count == 4, let pid = Int32(arguments[3]) else { stop("Expected exact simulator UDID and visible DeviceHub PID.") }
let udid = arguments[2]
func find(_ node: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if matching(node) { return node }
    guard depth < 32, textValue(node, "AXSubrole") != "iOSContentGroup" else { return nil }
    for child in value(node, "AXChildren") as? [AXUIElement] ?? [] {
        if let result = find(child, depth: depth + 1, matching: matching) { return result }
    }
    return nil
}
func showsOwnedSimulator(_ window: AXUIElement) -> Bool {
    if textValue(window, "AXTitle").contains(deviceName) { return true }
    guard let outline = find(window, matching: { textValue($0, "AXRole") == "AXOutline" }),
          let rows = value(outline, "AXSelectedRows") as? [AXUIElement] else { return false }
    return rows.contains { row in
        find(row, matching: { textValue($0, "AXIdentifier") == "TableRow.Device." + udid }) != nil
    }
}
let deadline = Date().addingTimeInterval(60)
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)
var lastWindows: [String] = []
repeat {
    let windows = value(app, "AXWindows") as? [AXUIElement] ?? []
    lastWindows = windows.map { textValue($0, "AXTitle") }
    print("PID \(pid), role \(textValue(app, "AXRole")), windows \(lastWindows)")
    for window in windows where showsOwnedSimulator(window) {
        guard let control = button(in: window, label: requested) else { continue }
        let result = AXUIElementPerformAction(control, kAXPressAction as CFString)
        guard result == .success else { stop("Device Hub rejected the pose button press: \(result.rawValue)") }
        print("Pressed \(requested) on \(deviceName) using the Device Hub window owner.")
        exit(0)
    }
    Thread.sleep(forTimeInterval: 2)
} while Date() < deadline
stop("The requested pose control was unavailable in the exact owned window. Windows: \(lastWindows)")
