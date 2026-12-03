import AppKit
import ApplicationServices

struct Failure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

func attribute(_ node: AXUIElement, _ key: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
}

func accessibilityPID(of element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
}

func focusedLabWindow(_ root: AXUIElement, pid: pid_t) -> AXUIElement? {
    guard let value = attribute(root, kAXFocusedWindowAttribute),
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    let window = value as! AXUIElement
    return accessibilityPID(of: window) == pid ? window : nil
}

func focusedApplicationPID() -> pid_t? {
    let system = AXUIElementCreateSystemWide()
    guard let focused = attribute(system, kAXFocusedApplicationAttribute),
          CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
    return accessibilityPID(of: focused as! AXUIElement)
}

func requestLabAppFocus(_ app: NSRunningApplication, root: AXUIElement) {
    guard focusedApplicationPID() != app.processIdentifier else { return }
    if AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
        _ = app.activate()
    }
}

func find(_ node: AXUIElement, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    if matching(node) { return node }
    for child in attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(child, matching: matching) { return match }
    }
    return nil
}

func wait(_ description: String, _ match: () -> AXUIElement?) throws -> AXUIElement {
    let limit = Date.now.addingTimeInterval(8)
    repeat {
        if let element = match() { return element }
        Thread.sleep(forTimeInterval: 0.06)
    } while Date.now < limit
    throw Failure("AX timeout: " + description)
}

func node(_ root: AXUIElement, id: String) throws -> AXUIElement {
    try wait(id) { find(root) { attribute($0, kAXIdentifierAttribute) as? String == id } }
}

func named(_ root: AXUIElement, _ label: String) throws -> AXUIElement {
    try wait(label) {
        find(root) { item in
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attribute(item, $0) as? String == label }
        }
    }
}

private func pressOnce(_ node: AXUIElement, file: StaticString, line: UInt) throws -> (AXError, String) {
    // Capture the target before pressing: a dismissed sheet can invalidate its AX button.
    let role = attribute(node, kAXRoleAttribute) as? String ?? "?"
    let id = attribute(node, kAXIdentifierAttribute) as? String ?? "?"
    let target = "AXPress \(role) id=\(id) at \(file):\(line)"
    guard attribute(node, kAXEnabledAttribute) as? Bool != false else { throw Failure("\(target): disabled") }
    let result = AXUIElementPerformAction(node, kAXPressAction as CFString)
    return (result, "\(target): AXError \(result.rawValue)")
}

func press(_ node: AXUIElement, file: StaticString = #fileID, line: UInt = #line) throws {
    let (result, detail) = try pressOnce(node, file: file, line: line)
    guard result == .success else { throw Failure(detail) }
}

func press<T>(_ node: AXUIElement, dismissesSheet: Bool = false, file: StaticString = #fileID, line: UInt = #line,
              verifyTransition: () throws -> T) throws -> T {
    let (result, detail) = try pressOnce(node, file: file, line: line)
    // macOS 26 can also reply -25205 after the sheet button has disappeared.
    guard [.success, .cannotComplete, .invalidUIElement].contains(result) ||
            (dismissesSheet && result == .attributeUnsupported) else { throw Failure(detail) }
    do {
        let value = try verifyTransition()
        if result != .success { print("\(detail); verified transition") }
        return value
    } catch { throw Failure("\(detail); \(error.localizedDescription)") }
}

func shortcut(_ pid: pid_t, key: CGKeyCode) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        event?.flags = [.maskCommand]
        event?.postToPid(pid)
    }
}

func window(_ root: AXUIElement, otherThan first: AXUIElement? = nil) throws -> AXUIElement {
    try wait("workspace window") {
        (attribute(root, kAXWindowsAttribute) as? [AXUIElement])?.first { $0 != first }
    }
}
