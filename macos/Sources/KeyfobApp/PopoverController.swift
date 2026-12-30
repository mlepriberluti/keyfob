import Foundation
import AppKit
import SwiftUI

public class PopoverController: NSObject, NSPopoverDelegate {
    private let popover: NSPopover
    private let viewModel = PopoverViewModel()
    private var globalClickMonitor: Any?

    public init(actions: PopoverActions) {
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true

        let hosting = NSHostingController(rootView: PopoverView(vm: viewModel, actions: actions))
        hosting.sizingOptions = .preferredContentSize
        pop.contentViewController = hosting

        self.popover = pop
        super.init()
        self.popover.delegate = self
    }

    public var isShown: Bool { popover.isShown }

    public func toggle(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            close()
        } else {
            show(relativeTo: button)
        }
    }

    public func show(relativeTo button: NSStatusBarButton) {
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installClickOutsideMonitor()
    }

    public func close() {
        popover.performClose(nil)
        removeClickOutsideMonitor()
    }

    public func popoverDidClose(_ notification: Notification) {
        removeClickOutsideMonitor()
    }

    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            if self?.popover.isShown == true {
                self?.close()
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }
}
