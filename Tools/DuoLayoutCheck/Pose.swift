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
guard arguments.count == 2 else { stop("Expected a pose and the owned simulator name.") }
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
let deadline = Date().addingTimeInterval(45)
var lastWindows: [String] = []
repeat {
    let apps = NSWorkspace.shared.runningApplications.filter {
        $0.executableURL?.lastPathComponent == "DeviceHub"
    }
    for app in apps {
        let accessibility = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(accessibility, 4)
        let windows = value(accessibility, "AXWindows") as? [AXUIElement] ?? []
        lastWindows = windows.map { textValue($0, "AXTitle") }
        for window in windows where textValue(window, "AXTitle").contains(deviceName) {
            guard let control = button(in: window, label: requested) else { continue }
            let result = AXUIElementPerformAction(control, kAXPressAction as CFString)
            guard result == .success else { stop("Device Hub rejected the pose button press: \(result.rawValue)") }
            print("Pressed \(requested) on \(deviceName) using Device Hub PID \(app.processIdentifier)")
            exit(0)
        }
    }
    Thread.sleep(forTimeInterval: 1)
} while Date() < deadline
stop("The named pose control was unavailable in the owned window. Windows: \(lastWindows)")
