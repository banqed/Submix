import SwiftUI
import AppKit
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var watching: AnyCancellable?
    private let mixer = Mixer()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let host = NSHostingView(rootView: ContentView(m: mixer) { [weak self] in self?.closeWindow() })
        host.sizingOptions = [.minSize, .maxSize]
        let w = ClassicWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = w
        watching = mixer.$menuBar.sink { [weak self] on in self?.setStatusItem(on) }
    }

    /// Dropping the taps hands every app back to its normal output.
    func applicationWillTerminate(_ notification: Notification) {
        mixer.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !mixer.menuBar }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    // MARK: Menu bar mode

    /// With "Menu bar" ticked (the default) the close box only hides the window, and Submix
    /// keeps mixing from its menu bar icon (and leaves the Dock). Unticked, closing quits.
    private func closeWindow() {
        guard mixer.menuBar else {
            NSApp.terminate(nil)
            return
        }
        FXWindows.shared.closeAll(mixer)
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func setStatusItem(_ on: Bool) {
        if on, statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "Submix")
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            statusItem = item
        } else if !on, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, checked: Bool = false) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = checked ? .on : .off
        }
        add(window?.isVisible == true ? "Hide Submix" : "Show Submix", #selector(toggleWindow))
        menu.addItem(.separator())
        add("Bypass", #selector(toggleBypass), checked: mixer.bypass)
        add("Mute Master", #selector(toggleMute), checked: mixer.masterMuted)
        if !mixer.scenes.isEmpty {
            menu.addItem(.separator())
            for scene in mixer.scenes {
                let item = menu.addItem(withTitle: scene.name, action: #selector(recallScene(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = scene.name
                item.state = scene.name == mixer.sceneName ? .on : .off
            }
        }
        menu.addItem(.separator())
        let status = menu.addItem(withTitle: mixer.status, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(.separator())
        add("Quit Submix", #selector(quit))
    }

    @objc private func toggleWindow() {
        if window?.isVisible == true { closeWindow() } else { showWindow() }
    }

    @objc private func toggleBypass() { mixer.bypass.toggle() }
    @objc private func toggleMute() { mixer.masterMuted.toggle() }
    @objc private func recallScene(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { mixer.recall(name) }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

@main
struct SubmixApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    var body: some Scene {
        Settings { EmptyView() }
    }
}
