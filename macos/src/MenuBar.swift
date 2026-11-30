import AppKit
import BobrwmUIABI
import SwiftUI

final class MenuBarController: NSObject, StatusMenuActions {
    private let callbacks: BWMenuBarCallbacks
    private let settingsModel: SettingsModel
    private let settingsActions: SettingsActions
    /// Created on first open. The SwiftUI panes and their Combine
    /// subscriptions pull in CoreUI/CoreAnimation state that would otherwise
    /// sit unused for the whole session if Settings is never opened.
    private var settingsWindow: SettingsWindowController?
    /// Which status-bar presentation is installed. Switched live from the
    /// daemon's settings snapshot.
    private var menuBarMode: MenuBarSetting
    private let statusItem: NSStatusItem
    private let statusMenu = StatusMenu()
    private let statusModel = StatusModel()
    /// Present only in `.full` mode; `.minimal` never constructs the SwiftUI
    /// status view.
    private var statusView: StatusBarHostingView?

    private var applicationNamesByProcessID: [Int32: String] = [:]

    init(callbacks: BWMenuBarCallbacks, configPath: String?, menuBar: UInt8) {
        self.callbacks = callbacks
        settingsModel = SettingsModel(configPath: configPath)
        settingsActions = SettingsActions(callbacks: callbacks)
        menuBarMode = MenuBarSetting(rawValue: menuBar) ?? .full
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        NSApplication.shared.mainMenu = MainMenu.make(target: self)
        statusItem.button?.setAccessibilityLabel("BobrWM")
        configureStatusItem(for: menuBarMode, force: true)
        rebuild()
    }

    func tearDown() {
        settingsWindow?.close()
        NSApplication.shared.mainMenu = nil
        statusItem.menu = nil
        statusView?.removeFromSuperview()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func setWorkspaces(_ workspaces: [WorkspaceInfo]) {
        settingsModel.setWorkspaces(workspaces)
        rebuild()
    }

    func setState(_ rawStates: UnsafeBufferPointer<BWWorkspaceState>) {
        let previousNames = applicationNamesByProcessID
        var currentNames: [Int32: String] = [:]
        var states: [UInt8: WorkspaceRuntimeState] = [:]
        currentNames.reserveCapacity(previousNames.count)
        states.reserveCapacity(rawStates.count)

        for state in rawStates {
            let processIDs = UnsafeBufferPointer(
                start: state.process_ids,
                count: state.process_count
            )
            var applicationNames: [String] = []
            applicationNames.reserveCapacity(processIDs.count)
            for processID in processIDs {
                let name = previousNames[processID] ?? applicationName(processID)
                currentNames[processID] = name
                if !applicationNames.contains(name) {
                    applicationNames.append(name)
                }
            }
            applicationNames.sort {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
            states[state.id] = .init(
                applicationNames: applicationNames,
                windowCount: state.window_count,
                isActive: state.is_active,
                isFocused: state.is_focused,
                displayOrder: state.display_order
            )
        }
        applicationNamesByProcessID = currentNames

        statusModel.message = nil
        settingsModel.setWorkspaceStates(states)
        statusMenu.update(settingsModel.workspaces)

        statusModel.chips = settingsModel.workspaces
            .filter(\.isActive)
            .sorted {
                let leftOrder = states[$0.id]?.displayOrder ?? UInt8.max
                let rightOrder = states[$1.id]?.displayOrder ?? UInt8.max
                return leftOrder == rightOrder ? $0.id < $1.id : leftOrder < rightOrder
            }
            .map(StatusModel.Chip.init)
        statusItem.button?.setAccessibilityValue(
            settingsModel.workspaces.first(where: \.isFocused)?.label)

        scheduleResize()
    }

    func setMessage(_ message: String) {
        statusModel.message = message
        scheduleResize()
    }

    func setConfigStatus(succeeded: Bool, message: String) {
        settingsModel.setConfigStatus(succeeded: succeeded, message: message)
    }

    func setSpacesWarnings(_ warnings: [SpacesWarning]) {
        settingsModel.setSpacesWarnings(warnings)
        statusMenu.setSpacesWarnings(warnings, target: self)
        statusModel.isSpacesWarningShown = !warnings.isEmpty
        statusItem.button?.toolTip = warnings.isEmpty
            ? nil
            : warnings.map(\.summary).joined(separator: "\n")
        scheduleResize()
    }

    func showSettingsIfPermissionRequired() {
        settingsModel.refreshAccessibility()
        if !settingsModel.accessibilityGranted {
            settingsWindowController().show(pane: .general)
        }
    }

    /// Build the settings window on first use and reuse it afterwards.
    private func settingsWindowController() -> SettingsWindowController {
        if let settingsWindow { return settingsWindow }
        let window = SettingsWindowController(model: settingsModel, actions: settingsActions)
        settingsWindow = window
        return window
    }

    /// Install the status-bar presentation for `mode`, replacing whatever is
    /// currently there. `.full` hosts the SwiftUI chips view and the workspace
    /// menu; `.minimal` is a plain title with a Quit-only menu, so the SwiftUI
    /// status view is never built.
    private func configureStatusItem(for mode: MenuBarSetting, force: Bool = false) {
        guard force || mode != menuBarMode else { return }
        menuBarMode = mode
        statusView?.removeFromSuperview()
        statusView = nil
        statusItem.menu = nil

        switch mode {
        case .full:
            // Deliberately not constrained to the button: the button's width
            // comes from statusItem.length, which is set from this view's
            // fitting size, so pinning the edges feeds that back into itself
            // and the measured width would only ever grow.
            let view = StatusBarHostingView(rootView: StatusBarView(model: statusModel))
            view.translatesAutoresizingMaskIntoConstraints = true
            view.sizingOptions = [.intrinsicContentSize]
            statusItem.button?.title = ""
            statusItem.button?.addSubview(view)
            statusView = view
            statusItem.menu = statusMenu.menu
            rebuild()
            scheduleResize()
        case .minimal:
            statusItem.length = NSStatusItem.variableLength
            statusItem.button?.title = "B"
            statusItem.menu = minimalMenu()
        }
    }

    private func minimalMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(StatusMenuActions.showSettings(_:)),
            keyEquivalent: ","
        )
        settings.keyEquivalentModifierMask = [.command]
        settings.target = self
        menu.addItem(settings)

        let reload = NSMenuItem(
            title: "Reload Config",
            action: #selector(StatusMenuActions.reloadConfig(_:)),
            keyEquivalent: ""
        )
        reload.target = self
        menu.addItem(reload)

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit BobrWM",
            action: #selector(StatusMenuActions.quit(_:)),
            keyEquivalent: "q"
        )
        quit.keyEquivalentModifierMask = [.command]
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    func setSettings(_ settings: BWSettings) {
        settingsModel.setSettings(settings)
        configureStatusItem(for: MenuBarSetting(rawValue: settings.menu_bar) ?? .full)
    }

    func setAppRules(_ rules: [AppRule]) {
        settingsModel.setAppRules(rules)
    }

    private func applicationName(_ processID: Int32) -> String {
        let application = NSRunningApplication(processIdentifier: processID)
        return application?.localizedName
            ?? application?.bundleIdentifier
            ?? "PID \(processID)"
    }

    /// NSStatusItem does not track a hosted view's intrinsic size, so both the
    /// item length and the view's own frame have to be pushed back after every
    /// content change.
    ///
    /// Deferred by one runloop turn on purpose: NSHostingView applies model
    /// changes asynchronously, so measuring inline reports the *previous*
    /// content's width and SwiftUI truncates the chips to fit it.
    private func scheduleResize() {
        DispatchQueue.main.async { [weak self] in
            self?.resizeStatusItem()
        }
    }

    private func resizeStatusItem() {
        guard let statusView else { return }
        statusView.layoutSubtreeIfNeeded()

        let width = statusView.fittingSize.width
        guard width > 0 else { return }

        statusView.frame = NSRect(
            x: 0,
            y: 0,
            width: width,
            height: NSStatusBar.system.thickness
        )
        statusItem.length = width
    }

    // The settings model keeps runtime state across reloads.
    private func rebuild() {
        statusMenu.rebuild(workspaces: settingsModel.workspaces, target: self)
    }

    func retile(_ sender: NSMenuItem) { callbacks.retile() }
    func reloadConfig(_ sender: NSMenuItem) { _ = callbacks.reload_config() }
    func openConfig(_ sender: NSMenuItem) { callbacks.open_config() }
    func showSettings(_ sender: NSMenuItem) { settingsWindowController().show() }
    func openSpacesSettings(_ sender: NSMenuItem) { SpacesWarning.openSettings() }

    // An accessory app is never frontmost, so the panel would open behind
    // the current app without activating first.
    func showAbout(_ sender: NSMenuItem) {
        NSApplication.shared.activate()
        NSApplication.shared.orderFrontStandardAboutPanel(nil)
    }
    func quit(_ sender: NSMenuItem) { callbacks.quit() }

    func switchToWorkspace(_ sender: NSMenuItem) {
        guard sender.tag > 0, sender.tag <= Int(UInt8.max) else { return }
        callbacks.switch_to_workspace(UInt8(sender.tag))
    }
}

/// Every entry point runs on the main thread: the window manager calls them
/// from its own AppKit main thread, never from the AX observer thread.
private var controller: MenuBarController?

private func borrowedString(_ pointer: UnsafePointer<CChar>?) -> String? {
    guard let pointer else { return nil }
    let value = String(cString: pointer)
    return value.isEmpty ? nil : value
}

@_cdecl("bw_menubar_init")
public func menuBarInit(
    _ callbacks: BWMenuBarCallbacks,
    _ configPath: UnsafePointer<CChar>?,
    _ menuBar: UInt8
) {
    guard controller == nil else { return }
    controller = MenuBarController(
        callbacks: callbacks,
        configPath: borrowedString(configPath),
        menuBar: menuBar
    )
    DispatchQueue.main.async {
        controller?.showSettingsIfPermissionRequired()
    }
}

@_cdecl("bw_menubar_deinit")
public func menuBarDeinit() {
    controller?.tearDown()
    controller = nil
}

private func shortcut(_ row: BWWorkspace) -> Shortcut? {
    guard let key = borrowedString(row.shortcut_key) else { return nil }

    let raw = row.shortcut_modifiers
    var modifiers: NSEvent.ModifierFlags = []
    if raw.control { modifiers.insert(.control) }
    if raw.option { modifiers.insert(.option) }
    if raw.shift { modifiers.insert(.shift) }
    if raw.command { modifiers.insert(.command) }
    return Shortcut(key: key, modifiers: modifiers)
}

@_cdecl("bw_menubar_set_workspaces")
public func menuBarSetWorkspaces(
    _ rows: UnsafePointer<BWWorkspace>?,
    _ count: Int
) {
    guard let controller else { return }

    let buffer = UnsafeBufferPointer(start: rows, count: count)
    controller.setWorkspaces(buffer.map { row in
        .init(
            id: row.id,
            name: borrowedString(row.name) ?? "",
            shortcut: shortcut(row)
        )
    })
}

@_cdecl("bw_menubar_set_state")
public func menuBarSetState(_ states: UnsafePointer<BWWorkspaceState>?, _ count: Int) {
    guard let controller else { return }

    let buffer = UnsafeBufferPointer(start: states, count: count)
    controller.setState(buffer)
}

@_cdecl("bw_menubar_set_settings")
public func menuBarSetSettings(_ settings: BWSettings) {
    controller?.setSettings(settings)
}

@_cdecl("bw_menubar_set_app_rules")
public func menuBarSetAppRules(_ rules: UnsafePointer<BWAppRule>?, _ count: Int) {
    guard let controller else { return }

    let buffer = UnsafeBufferPointer(start: rules, count: count)
    controller.setAppRules(buffer.map { row in
        AppRule(
            appID: String(cString: row.app_id),
            workspace: row.workspace == 0 ? nil : row.workspace,
            floats: row.floating
        )
    })
}

@_cdecl("bw_menubar_set_message")
public func menuBarSetMessage(_ message: UnsafePointer<CChar>?) {
    guard let controller, let message = borrowedString(message) else { return }
    controller.setMessage(message)
}

@_cdecl("bw_menubar_set_spaces_warnings")
public func menuBarSetSpacesWarnings(_ rearrangesAutomatically: Bool, _ displaysShareSpaces: Bool) {
    var warnings: [SpacesWarning] = []
    if rearrangesAutomatically { warnings.append(.rearrangesAutomatically) }
    if displaysShareSpaces { warnings.append(.displaysShareSpaces) }
    controller?.setSpacesWarnings(warnings)
}

@_cdecl("bw_menubar_set_config_status")
public func menuBarSetConfigStatus(_ succeeded: Bool, _ message: UnsafePointer<CChar>?) {
    guard let controller, let message = borrowedString(message) else { return }
    controller.setConfigStatus(succeeded: succeeded, message: message)
}
