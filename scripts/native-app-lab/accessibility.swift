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

/// Walk in display order even when AXChildren links back to a visited element.
func find(_ root: AXUIElement, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    var pending = [root]
    var seen = Set<AXUIElement>()
    while let node = pending.popLast() {
        guard seen.insert(node).inserted else { continue }
        if matching(node) { return node }
        if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
            pending.append(contentsOf: children.reversed())
        }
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

/// The title bar of a window. Page actions live in this toolbar, beside the
/// page content rather than inside it.
func toolbar(of window: AXUIElement) -> AXUIElement? {
    find(window) { attribute($0, kAXRoleAttribute) as? String == kAXToolbarRole }
}

/// Waits for an enabled title bar control whose identifier, title or
/// description is `key`.
func toolbarControl(_ window: AXUIElement, _ key: String) throws -> AXUIElement {
    try wait("title bar control " + key) {
        toolbar(of: window).flatMap { bar in
            find(bar) { item in
                attribute(item, kAXEnabledAttribute) as? Bool != false &&
                    [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains { attribute(item, $0) as? String == key }
            }
        }
    }
}

private func isMenuButton(_ item: AXUIElement) -> Bool {
    [kAXMenuButtonRole, kAXPopUpButtonRole].contains(attribute(item, kAXRoleAttribute) as? String ?? "")
}

/// The ellipsis menu of a list row: inside the row, or the first menu button
/// after it among its AX siblings. Without one the row's context menu opens.
func rowMenu(of row: AXUIElement) -> AXUIElement {
    if let inner = find(row, matching: isMenuButton) { return inner }
    guard let parent = attribute(row, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return row }
    let siblings = attribute(parent as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
    guard let index = siblings.firstIndex(of: row) else { return row }
    return siblings[(index + 1)...].lazy.compactMap { find($0, matching: isMenuButton) }.first ?? row
}

/// Opens `menu` (a menu button, or any element with a context menu) and waits
/// for its enabled item whose identifier or title is one of `keys`. Items exist
/// in AX only while their menu is open: below the menu button, or at the
/// application level for a context menu. The menu bar is never searched.
func menuItem(_ keys: [String], opening menu: AXUIElement, in app: AXUIElement) throws -> AXUIElement {
    let action = isMenuButton(menu) ? kAXPressAction : kAXShowMenuAction
    let opened = AXUIElementPerformAction(menu, action as CFString)
    guard [.success, .cannotComplete].contains(opened) else {
        throw Failure("Cannot open the menu for \(keys.joined(separator: " / ")): AXError \(opened.rawValue)")
    }
    return try wait("menu item " + keys.joined(separator: " / ")) {
        let menus = [menu] + (attribute(app, kAXChildrenAttribute) as? [AXUIElement] ?? [])
            .filter { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
        return menus.lazy.compactMap { owner in
            find(owner) { item in
                attribute(item, kAXRoleAttribute) as? String == kAXMenuItemRole &&
                    attribute(item, kAXEnabledAttribute) as? Bool != false &&
                    [kAXIdentifierAttribute, kAXTitleAttribute].contains { keys.contains(attribute(item, $0) as? String ?? "") }
            }
        }.first
    }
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
