import AppKit
import ServiceManagement

// This app replaces the macOS Cmd+Tab switcher.
//
// How it works, in short:
//   1. A "keyboard event tap" watches every key press on the system, so we can
//      notice Cmd+Tab before macOS does and swallow it.
//   2. On Cmd+Tab we ask every running app for its windows (through the
//      Accessibility API, which also reports minimized windows) and show them
//      in a floating panel.
//   3. Tab / arrow keys move the selection. Releasing Cmd switches to the
//      selected window, un-minimizing it if needed.
//
// This needs the Accessibility and Input Monitoring permissions.

// MARK: - Model

/// One row in the list: a single window, or an app that has no windows.
struct WindowItem {
    let app: NSRunningApplication
    let window: AXUIElement?    // nil when the app has no windows (e.g. Finder with none open)
    let title: String           // the window title, empty if unknown
    let isMinimized: Bool
    var windowID: CGWindowID = 0   // system window number, 0 if unknown
}

/// Private but long-stable Accessibility call that returns the system window number
/// of a window element. Lets us match Accessibility windows to CGWindowList entries.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

// Global state. It is global because the event tap callback below is a plain
// C-style function and cannot capture variables.

/// Process IDs of apps, most recently used first. Used to order the list.
var recentlyUsedPIDs: [pid_t] = []
/// The rows currently shown in the panel.
var listItems: [WindowItem] = []
/// Which row is highlighted.
var selectedIndex = 0
/// True while the panel is open. Also decides whether we swallow key presses.
var isPanelVisible = false
/// The keyboard event tap. Kept so we can switch it back on if macOS disables it.
var eventTap: CFMachPort?

/// Window numbers of windows we switched to, most recent first. Only used to order
/// minimized windows, which have no position in the on-screen stacking order.
var recentlyUsedWindowIDs: [CGWindowID] = []

/// Moves an app to the front of the "recently used" order.
func markAsRecentlyUsed(_ pid: pid_t) {
    recentlyUsedPIDs.removeAll { $0 == pid }
    recentlyUsedPIDs.insert(pid, at: 0)
}

/// Reads one Accessibility attribute (title, minimized state, ...) from a UI element.
/// Returns nil if the attribute is missing or has a different type than expected.
func accessibilityAttribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
}

/// Collects the windows of all running apps, apps used most recently first.
func buildWindowItems() -> [WindowItem] {
    // Only normal apps (the ones with a Dock icon), not background helpers.
    let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }

    // Apps we have never seen activated get the lowest rank, so they sort last.
    let recencyRank = { (app: NSRunningApplication) in recentlyUsedPIDs.firstIndex(of: app.processIdentifier) ?? Int.max }
    let sortedApps = runningApps.sorted { recencyRank($0) < recencyRank($1) }

    var windowItems: [WindowItem] = []
    for app in sortedApps {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        // Don't wait long for an app that is frozen, or opening the list would hang.
        AXUIElementSetMessagingTimeout(appElement, 0.15)

        // Unlike CGWindowListCopyWindowInfo, this also includes minimized windows.
        let windows: [AXUIElement] = accessibilityAttribute(appElement, kAXWindowsAttribute) ?? []

        var appHasListedWindow = false
        for window in windows {
            // Skip toolbars, palettes, popovers and similar. Keep real windows and dialogs.
            let subrole: String = accessibilityAttribute(window, kAXSubroleAttribute) ?? ""
            guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { continue }

            let title: String = accessibilityAttribute(window, kAXTitleAttribute) ?? ""
            let isMinimized: Bool = accessibilityAttribute(window, kAXMinimizedAttribute) ?? false
            var windowID: CGWindowID = 0
            _ = _AXUIElementGetWindow(window, &windowID)
            windowItems.append(WindowItem(app: app, window: window, title: title, isMinimized: isMinimized, windowID: windowID))
            appHasListedWindow = true
        }

        // An app with no windows still gets a row, so you can switch to it.
        if !appHasListedWindow { windowItems.append(WindowItem(app: app, window: nil, title: "", isMinimized: false)) }
    }

    // Order the rows by when each window was last used, across all apps:
    //   0. visible windows, in on-screen stacking order (front first)
    //   1. minimized windows, most recently switched-to first
    //   2. windows on other Spaces, by app recency
    //   3. apps with no windows, by app recency
    // The original index breaks ties, which keeps the app recency order.
    let onScreenInfo = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let stackingOrder: [CGWindowID] = onScreenInfo.compactMap { info in
        guard (info[kCGWindowLayer as String] as? Int) == 0 else { return nil }
        return (info[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }
    }
    let sortKey = { (item: WindowItem) -> (Int, Int) in
        if item.window == nil { return (3, 0) }
        if item.isMinimized { return (1, recentlyUsedWindowIDs.firstIndex(of: item.windowID) ?? Int.max) }
        if let position = stackingOrder.firstIndex(of: item.windowID) { return (0, position) }
        return (2, 0)
    }
    return windowItems.enumerated().sorted { a, b in
        let (keyA, keyB) = (sortKey(a.element), sortKey(b.element))
        if keyA != keyB { return keyA < keyB }
        return a.offset < b.offset
    }.map { $0.element }
}

/// Brings a window to the front, restoring it first if it was minimized.
func activate(_ item: WindowItem) {
    if let window = item.window {
        if item.isMinimized {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        // Put this window on top of the app's other windows and mark it as the main one.
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }
    // Bring the app itself to the front.
    item.app.activate()
}

// MARK: - UI

// Layout, in points.
let rowHeight: CGFloat = 36
let padding: CGFloat = 10
let panelWidth: CGFloat = 520

/// Draws all rows by hand. This is lighter than building a view for each row.
final class ListView: NSView {
    // Makes y = 0 the top of the view, so rows can be laid out top to bottom.
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for (index, item) in listItems.enumerated() {
            let rowRect = NSRect(x: padding, y: padding + CGFloat(index) * rowHeight,
                                 width: bounds.width - 2 * padding, height: rowHeight)

            // Highlight the selected row with a rounded rectangle.
            if index == selectedIndex {
                NSColor.selectedContentBackgroundColor.setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 8, yRadius: 8).fill()
            }

            // Minimized windows are drawn faded.
            let alpha: CGFloat = item.isMinimized ? 0.55 : 1

            // App icon on the left.
            item.app.icon?.draw(in: NSRect(x: rowRect.minX + 8, y: rowRect.minY + 6, width: 24, height: 24),
                                from: .zero, operation: .sourceOver, fraction: alpha,
                                respectFlipped: true, hints: nil)

            // Text: "App name — window title". The title is left out if it is empty or
            // identical to the app name.
            let appName = item.app.localizedName ?? "?"
            var text = item.title.isEmpty || item.title == appName ? appName : "\(appName) — \(item.title)"
            if item.isMinimized { text += "  (minimized)" }

            // White text on the highlight, normal text color otherwise.
            let textColor: NSColor = index == selectedIndex ? .white : .labelColor.withAlphaComponent(alpha)
            // Cut long titles with "…" instead of letting them overflow.
            let paragraphStyle = NSMutableParagraphStyle(); paragraphStyle.lineBreakMode = .byTruncatingTail
            (text as NSString).draw(
                in: NSRect(x: rowRect.minX + 42, y: rowRect.minY + 9, width: rowRect.width - 52, height: 18),
                withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: textColor,
                                 .paragraphStyle: paragraphStyle])
        }
    }
}

/// The floating window that holds the list. Created once and reused.
let switcherPanel: NSPanel = {
    // Borderless and non-activating: it appears without taking focus from the current app.
    let newPanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    newPanel.level = .popUpMenu          // draw above normal windows
    newPanel.isOpaque = false            // lets the rounded corners and blur show through
    newPanel.backgroundColor = .clear
    newPanel.hasShadow = true
    // Show on every Space and above full-screen apps.
    newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

    // Blurred, translucent background with rounded corners.
    let backgroundView = NSVisualEffectView()
    backgroundView.material = .hudWindow
    backgroundView.state = .active
    backgroundView.wantsLayer = true
    backgroundView.layer?.cornerRadius = 14
    backgroundView.layer?.masksToBounds = true
    newPanel.contentView = backgroundView

    // The list is the only subview. showPanel() sets its size.
    backgroundView.addSubview(ListView(frame: .zero))
    return newPanel
}()

/// Sizes and centers the panel on the screen the mouse is on, then shows it.
/// Also called again after a row is removed, to shrink the panel.
func showPanel() {
    // Tall enough for all rows, but never taller than 800 points.
    let panelHeight = min(CGFloat(listItems.count) * rowHeight + 2 * padding, 800)
    let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main!
    let panelFrame = NSRect(x: screen.frame.midX - panelWidth / 2, y: screen.frame.midY - panelHeight / 2,
                            width: panelWidth, height: panelHeight)
    switcherPanel.setFrame(panelFrame, display: false)

    // Resize the list to fill the panel and redraw it.
    switcherPanel.contentView?.subviews.first?.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
    switcherPanel.contentView?.subviews.first?.needsDisplay = true

    // "Regardless" because our app is not the active app.
    switcherPanel.orderFrontRegardless()
    isPanelVisible = true
}

/// Hides the panel and forgets the rows.
func hidePanel() {
    switcherPanel.orderOut(nil)
    isPanelVisible = false
    listItems = []
}

/// Moves the highlight by `step` rows (+1 down, -1 up), wrapping around at the ends.
func moveSelection(by step: Int) {
    guard !listItems.isEmpty else { return }
    selectedIndex = (selectedIndex + step + listItems.count) % listItems.count
    switcherPanel.contentView?.subviews.first?.needsDisplay = true   // redraw
}

// MARK: - Actions on the selected row

/// Cmd+Q: asks the selected app to quit, which closes all of its windows.
func quitSelectedApp() {
    guard selectedIndex < listItems.count else { return }
    let appToQuit = listItems[selectedIndex].app
    appToQuit.terminate()

    // Remove every row of that app, not only the selected one.
    listItems.removeAll { $0.app.processIdentifier == appToQuit.processIdentifier }
    refreshPanelAfterRemoval()
}

/// Cmd+W: closes only the selected window, by pressing its red close button.
/// If it is the app's last window, the app is quit instead.
func closeSelectedWindow() {
    guard selectedIndex < listItems.count, let window = listItems[selectedIndex].window else { return }

    let appPID = listItems[selectedIndex].app.processIdentifier
    let windowCount = listItems.filter { $0.app.processIdentifier == appPID && $0.window != nil }.count
    if windowCount == 1 { quitSelectedApp(); return }

    if let closeButton: AXUIElement = accessibilityAttribute(window, kAXCloseButtonAttribute) {
        AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
    }
    listItems.remove(at: selectedIndex)
    refreshPanelAfterRemoval()
}

/// Shared by quit and close: closes the panel if nothing is left, otherwise keeps the
/// selection in range and redraws a smaller panel.
func refreshPanelAfterRemoval() {
    if listItems.isEmpty { hidePanel(); return }
    selectedIndex = min(selectedIndex, listItems.count - 1)
    showPanel()
}

/// Called when Cmd is released: hides the panel and switches to the selected row.
func commitSelection() {
    let chosenItem = selectedIndex < listItems.count ? listItems[selectedIndex] : nil
    hidePanel()
    if let chosenItem {
        activate(chosenItem)
        markAsRecentlyUsed(chosenItem.app.processIdentifier)
        if chosenItem.windowID != 0 {
            recentlyUsedWindowIDs.removeAll { $0 == chosenItem.windowID }
            recentlyUsedWindowIDs.insert(chosenItem.windowID, at: 0)
        }
    }
}

// MARK: - Event tap

// Key codes are hardware-based numbers, so they do not depend on the keyboard layout.
let tabKeyCode: Int64 = 48, escapeKeyCode: Int64 = 53, qKeyCode: Int64 = 12, wKeyCode: Int64 = 13
let leftArrowKeyCode: Int64 = 123, rightArrowKeyCode: Int64 = 124
let downArrowKeyCode: Int64 = 125, upArrowKeyCode: Int64 = 126

/// Called by macOS for every key event on the system.
/// Return `nil` to swallow the event (no other app sees it), or pass it on unchanged.
/// This runs for every key press, so it must stay fast or macOS will disable the tap.
let eventTapCallback: CGEventTapCallBack = { _, eventType, event, _ in
    // macOS turns the tap off if it is too slow. Turn it back on.
    if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }

    let modifierFlags = event.flags
    switch eventType {
    case .keyDown:
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        // Cmd+Tab (or Cmd+Shift+Tab). Combinations with Option or Control are left to macOS.
        if keyCode == tabKeyCode && modifierFlags.contains(.maskCommand)
            && !modifierFlags.contains(.maskAlternate) && !modifierFlags.contains(.maskControl) {
            let isGoingBackwards = modifierFlags.contains(.maskShift)
            if !isPanelVisible {
                // First press: build the list and open the panel. Start on the second
                // row, because the first row is the window you are already in.
                // With Shift, start on the last row instead.
                listItems = buildWindowItems()
                selectedIndex = listItems.count > 1 ? (isGoingBackwards ? listItems.count - 1 : 1) : 0
                showPanel()
            } else {
                // Panel already open: move the highlight.
                moveSelection(by: isGoingBackwards ? -1 : 1)
            }
            return nil
        }

        // While the panel is open we take over the keyboard, and swallow every key press
        // so that nothing is typed into the app behind it.
        if isPanelVisible {
            if keyCode == escapeKeyCode { hidePanel() }                                      // cancel
            else if keyCode == wKeyCode && modifierFlags.contains(.maskCommand) { closeSelectedWindow() }
            else if keyCode == qKeyCode && modifierFlags.contains(.maskCommand) { quitSelectedApp() }
            else if keyCode == downArrowKeyCode || keyCode == rightArrowKeyCode { moveSelection(by: 1) }
            else if keyCode == upArrowKeyCode || keyCode == leftArrowKeyCode { moveSelection(by: -1) }
            return nil
        }

    case .keyUp:
        // Swallow key releases too while open, to match the swallowed key presses.
        if isPanelVisible { return nil }

    case .flagsChanged:
        // Fired when a modifier key is pressed or released. No Cmd in the flags means the
        // user let go of Cmd, so switch to the selected row.
        if isPanelVisible && !modifierFlags.contains(.maskCommand) { commitSelection() }

    default: break
    }

    // Not our event: let it through to the app that is in front.
    return Unmanaged.passUnretained(event)
}

// MARK: - Main

let sharedApplication = NSApplication.shared
// "Accessory" apps have no Dock icon and no main menu bar. Only the status item below.
sharedApplication.setActivationPolicy(.accessory)

/// Owns the "Launch at Login" menu item and keeps its checkmark in sync.
final class LaunchAtLoginMenuItem: NSObject, NSMenuDelegate {
    let menuItem = NSMenuItem(title: "Launch at Login", action: #selector(toggle), keyEquivalent: "")

    override init() {
        super.init()
        menuItem.target = self
        updateCheckmark()
    }

    /// Turns launching at login on or off for this app.
    @objc func toggle() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Could not change Launch at Login: \(error)")
        }
        updateCheckmark()
    }

    func updateCheckmark() {
        menuItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// The user can also change this in System Settings, so refresh when the menu opens.
    func menuWillOpen(_ menu: NSMenu) { updateCheckmark() }
}

// The menu-bar icon, with "Launch at Login" and "Quit Tab" items.
let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Tab")
let launchAtLoginMenuItem = LaunchAtLoginMenuItem()
let statusMenu = NSMenu()
statusMenu.delegate = launchAtLoginMenuItem
statusMenu.addItem(launchAtLoginMenuItem.menuItem)
statusMenu.addItem(.separator())
statusMenu.addItem(NSMenuItem(title: "Quit Tab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
statusItem.menu = statusMenu

// Ask macOS to show the "grant Accessibility access" prompt if we don't have it yet.
let promptOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
_ = AXIsProcessTrustedWithOptions(promptOptions)   // shows the permission prompt

// Keep the "recently used" order up to date: note every app that comes to the front.
NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
) { notification in
    if let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        markAsRecentlyUsed(activatedApp.processIdentifier)
    }
}
// Also record the app that is in front right now.
if let frontmostApp = NSWorkspace.shared.frontmostApplication { markAsRecentlyUsed(frontmostApp.processIdentifier) }

// The event types the tap listens to: key presses, key releases and modifier changes.
let eventMask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    | (1 << CGEventType.flagsChanged.rawValue)

/// Creates the event tap and starts delivering events to `eventTapCallback`.
/// Returns false if macOS refuses, which means the permissions have not been granted yet.
func installEventTap() -> Bool {
    guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                       eventsOfInterest: eventMask, callback: eventTapCallback, userInfo: nil) else { return false }
    eventTap = port
    // Attach the tap to the main run loop, so events are handled on the main thread.
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    // The menu-bar icon is dimmed while the tap is not working.
    statusItem.button?.appearsDisabled = false
    return true
}

// Keep running until permissions are granted, then install the tap.
// Without this retry the app would have to be relaunched after granting access.
if !installEventTap() {
    statusItem.button?.appearsDisabled = true
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
        if installEventTap() { timer.invalidate() }
    }
}

// Start the event loop. This call never returns.
sharedApplication.run()