import Foundation
import AppKit
import Combine

public class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popoverController: PopoverController!
    private var cancellables: Set<AnyCancellable> = []

    public func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "io.github.mlepriberluti.keyfob.statusitem"
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let actions = PopoverActions(
            onClose: { [weak self] in self?.popoverController.close() },
            onOpenSetupWizard: { SetupWizardWindowController.shared.showWizard() },
            onOpenProfiles: { ManageProfilesWindowController.shared.showManageWindow() },
            onOpenAddProfile: { AddProfileWindowController.shared.showAddWindow() },
            onOpenPreferences: { PreferencesWindowController.shared.showPreferences() },
            onOpenLogs: { LogWindowController.shared.showLogWindow() },
            onOpenDoctor: { DoctorWindowController.shared.showDoctorWindow() },
            onChooseCLI: { [weak self] in self?.chooseCLIExecutable() },
            onStopLockHolder: { [weak self] holder in self?.confirmStopLockHolder(holder) },
            onQuit: { NSApplication.shared.terminate(nil) }
        )
        popoverController = PopoverController(actions: actions)

        KeyfobBackend.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateStatusItem() }
            }
            .store(in: &cancellables)

        ConfigManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateStatusItem() }
            }
            .store(in: &cancellables)

        KeyfobBackend.shared.start()
        updateStatusItem()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Keyfob", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let backend = KeyfobBackend.shared
        let presentation = MenuBarIconRenderer.presentation(
            status: backend.currentStatus,
            activeOperation: backend.activeOperation,
            signInRequired: backend.signInRequired,
            lockContendedSince: backend.lockContendedSince,
            displayStyle: ConfigManager.shared.menuBarDisplayStyle
        )
        MenuBarIconRenderer.apply(to: button, presentation: presentation)
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        let event = NSApp.currentEvent
        let isRightClick = (event?.type == .rightMouseUp)
            || (event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            popoverController.close()
            showContextMenu(for: button)
        } else {
            popoverController.toggle(relativeTo: button)
        }
    }

    private func showContextMenu(for button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let backend = KeyfobBackend.shared
        let isRunning = backend.isRunningOperation

        let renewAll = NSMenuItem(title: "Renew All Credentials", action: #selector(onRenewAll), keyEquivalent: "r")
        renewAll.target = self
        renewAll.isEnabled = !isRunning && !backend.currentStatus.configMissing
        menu.addItem(renewAll)

        if let quick = ConfigManager.shared.effectiveQuickRenewProfile(from: backend.currentStatus.profiles) {
            let quickRenew = NSMenuItem(title: "Quick Renew (\(quick))", action: #selector(onQuickRenew), keyEquivalent: "k")
            quickRenew.target = self
            quickRenew.isEnabled = !isRunning
            menu.addItem(quickRenew)
        }

        if !backend.currentStatus.profiles.isEmpty {
            let defaultMenuItem = NSMenuItem(title: "AWS [default] Profile", action: nil, keyEquivalent: "")
            let defaultSubmenu = NSMenu()
            defaultSubmenu.autoenablesItems = false
            let currentDefault = backend.currentStatus.defaultProfile

            let noneItem = NSMenuItem(title: "None", action: #selector(onSelectDefaultProfile(_:)), keyEquivalent: "")
            noneItem.target = self
            noneItem.representedObject = ""
            noneItem.state = (currentDefault == nil) ? .on : .off
            noneItem.isEnabled = !isRunning
            defaultSubmenu.addItem(noneItem)
            defaultSubmenu.addItem(NSMenuItem.separator())

            let maxSubmenuProfiles = 25
            let sortedProfiles = backend.currentStatus.profiles.sorted { lhs, rhs in
                if lhs.name == currentDefault { return true }
                if rhs.name == currentDefault { return false }
                if lhs.enabled != rhs.enabled { return lhs.enabled }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            for profile in sortedProfiles.prefix(maxSubmenuProfiles) {
                let item = NSMenuItem(title: profile.name, action: #selector(onSelectDefaultProfile(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = profile.name
                item.state = (currentDefault == profile.name) ? .on : .off
                item.isEnabled = !isRunning
                defaultSubmenu.addItem(item)
            }
            if sortedProfiles.count > maxSubmenuProfiles {
                defaultSubmenu.addItem(NSMenuItem.separator())
                let moreItem = NSMenuItem(
                    title: "More (\(sortedProfiles.count - maxSubmenuProfiles) more in Manage Profiles…)",
                    action: #selector(onManageProfiles),
                    keyEquivalent: ""
                )
                moreItem.target = self
                defaultSubmenu.addItem(moreItem)
            }
            defaultMenuItem.submenu = defaultSubmenu
            menu.addItem(defaultMenuItem)
        }

        let refresh = NSMenuItem(title: "Refresh Status", action: #selector(onRefresh), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !isRunning
        menu.addItem(refresh)

        if let op = backend.activeOperation {
            let cancel = NSMenuItem(title: op.cancelTitle, action: #selector(onCancel), keyEquivalent: ".")
            cancel.target = self
            menu.addItem(cancel)
        }

        menu.addItem(NSMenuItem.separator())

        let discover = NSMenuItem(title: "Setup & Discover Accounts…", action: #selector(onSetupWizard), keyEquivalent: "")
        discover.target = self
        menu.addItem(discover)

        let profiles = NSMenuItem(title: "Manage Profiles…", action: #selector(onManageProfiles), keyEquivalent: "m")
        profiles.target = self
        menu.addItem(profiles)

        let cleanup = NSMenuItem(title: "Clean Up AWS CLI Files…", action: #selector(onCleanupAWSFiles), keyEquivalent: "")
        cleanup.target = self
        menu.addItem(cleanup)

        let doctor = NSMenuItem(title: "Run Doctor…", action: #selector(onDoctor), keyEquivalent: "")
        doctor.target = self
        menu.addItem(doctor)

        let logs = NSMenuItem(title: "View Logs…", action: #selector(onViewLogs), keyEquivalent: "l")
        logs.target = self
        menu.addItem(logs)

        let prefs = NSMenuItem(title: "Settings…", action: #selector(onPreferences), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit Keyfob", action: #selector(onQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func onRenewAll() { KeyfobBackend.shared.renewAll() }
    @objc private func onQuickRenew() { KeyfobBackend.shared.quickRenew() }
    @objc private func onSelectDefaultProfile(_ sender: NSMenuItem) {
        let name = (sender.representedObject as? String) ?? ""
        if name.isEmpty {
            KeyfobBackend.shared.clearDefaultProfile()
        } else {
            KeyfobBackend.shared.setDefaultProfile(name)
        }
    }
    @objc private func onRefresh() { KeyfobBackend.shared.refreshStatus() }
    @objc private func onCancel() { KeyfobBackend.shared.cancelCurrentOperation() }
    @objc private func onSetupWizard() { SetupWizardWindowController.shared.showWizard() }
    @objc private func onManageProfiles() { ManageProfilesWindowController.shared.showManageWindow() }
    @objc private func onCleanupAWSFiles() { CleanupProfilesWindowController.shared.showCleanupWindow() }
    @objc private func onDoctor() { DoctorWindowController.shared.showDoctorWindow() }
    @objc private func onViewLogs() { LogWindowController.shared.showLogWindow() }
    @objc private func onPreferences() { PreferencesWindowController.shared.showPreferences() }
    @objc private func onQuit() { NSApplication.shared.terminate(nil) }

    private func chooseCLIExecutable() {
        let panel = NSOpenPanel()
        panel.title = "Locate the `keyfob` CLI executable"
        panel.message = "Select the `keyfob` binary (for example ~/.local/bin/keyfob or /opt/homebrew/bin/keyfob)."
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            if ConfigManager.shared.setCustomCLIPath(url.path) {
                KeyfobBackend.shared.refreshStatus()
            } else {
                let alert = NSAlert()
                alert.messageText = "Not an executable file"
                alert.informativeText = "Choose an executable `keyfob` binary."
                alert.alertStyle = .warning
                alert.window.level = .floating
                alert.runModal()
            }
        }
    }

    private func confirmStopLockHolder(_ holder: LockHolder) {
        popoverController.close()

        let alert = NSAlert()
        alert.messageText = "Stop PID \(holder.pid)?"
        alert.informativeText = "\(holder.command)\n\nThis signals that process and anything "
            + "it started, releasing the lock. Credential files are written atomically so "
            + "stopping part-way will not leave a half-written file."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Stop It")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .floating

        if alert.runModal() == .alertFirstButtonReturn {
            KeyfobBackend.shared.stopLockHolder(pid: holder.pid)
        }
    }

    private func isStatusItemReachableOnScreen() -> Bool {
        guard let item = statusItem,
              item.isVisible,
              let button = item.button,
              let win = button.window,
              win.occlusionState.contains(.visible),
              win.frame.width > 0 else {
            return false
        }
        if let screen = win.screen ?? NSScreen.main,
           let rightArea = screen.auxiliaryTopRightArea,
           rightArea.width > 0 {
            return rightArea.intersects(win.frame)
        }
        return true
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if KeyfobBackend.shared.currentStatus.configMissing {
            SetupWizardWindowController.shared.showWizard()
            return true
        }
        if isStatusItemReachableOnScreen(), let button = statusItem?.button {
            popoverController.show(relativeTo: button)
        } else {
            ManageProfilesWindowController.shared.showManageWindow()
        }
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        KeyfobBackend.shared.stop()
    }
}
