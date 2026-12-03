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

func press(_ node: AXUIElement) throws {
    guard attribute(node, kAXEnabledAttribute) as? Bool != false,
          AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else { throw Failure("AX press failed") }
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
