import SwiftUI
import AppKit

@main
struct XplayApp: App {
    @StateObject private var controller = CaptureController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .frame(minWidth: 640, minHeight: 360)
                .background(WindowAccessor())
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            StrippedMenus()
            CommandMenu("Source") {
                SourceMenu(controller: controller)
            }
            CommandMenu("Quality") {
                QualityMenu(controller: controller)
            }
        }
    }
}

/// Everything SwiftUI puts in the menu bar by default that a video window has
/// no use for. Folded into one `Commands` type: the builder takes ten children.
/// Display is absent on purpose — `DisplayMenu` builds that one in AppKit,
/// because a menu carrying an `NSSlider` cannot be expressed here.
private struct StrippedMenus: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) { }
        CommandGroup(replacing: .help) { }
        CommandGroup(replacing: .pasteboard) { }
        CommandGroup(replacing: .textEditing) { }
        CommandGroup(replacing: .textFormatting) { }
        CommandGroup(replacing: .undoRedo) { }
        CommandGroup(replacing: .toolbar) { }
        CommandGroup(replacing: .sidebar) { }
    }
}

private struct SourceMenu: View {
    @ObservedObject var controller: CaptureController

    var body: some View {
        if controller.availableDevices.isEmpty {
            Text("No capture devices")
        } else {
            ForEach(controller.availableDevices, id: \.uniqueID) { device in
                Button {
                    controller.select(device: device)
                } label: {
                    if device.uniqueID == controller.currentDeviceID {
                        Label(device.localizedName, systemImage: "checkmark")
                    } else {
                        Text(device.localizedName)
                    }
                }
            }
        }
        Divider()
        Button("Refresh Devices") {
            controller.refreshDevices()
        }
        .keyboardShortcut("r", modifiers: .command)
    }
}

private struct QualityMenu: View {
    @ObservedObject var controller: CaptureController

    var body: some View {
        if controller.availableModes.isEmpty {
            Text("No capture device")
        } else {
            Button {
                controller.selectAutoMode()
            } label: {
                let title = "Auto — \(controller.availableModes[0].label)"
                if controller.isAutoMode {
                    Label(title, systemImage: "checkmark")
                } else {
                    Text(title)
                }
            }
            Divider()
            ForEach(controller.modeGroups) { group in
                Menu(group.label) {
                    ForEach(group.modes) { mode in
                        Button {
                            controller.select(mode: mode)
                        } label: {
                            if !controller.isAutoMode, mode == controller.activeMode {
                                Label(mode.rateLabel, systemImage: "checkmark")
                            } else {
                                Text(mode.rateLabel)
                            }
                        }
                    }
                }
            }
            Divider()
            Text(controller.audioStatusText)
        }
    }
}


private struct WindowAccessor: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowReportingView {
        let v = WindowReportingView()
        v.onWindowChange = { [coordinator = context.coordinator] window in
            coordinator.attach(to: window)
        }
        return v
    }

    func updateNSView(_ nsView: WindowReportingView, context: Context) {}

    /// AppKit tells us exactly when the hosting window exists. A one-shot
    /// `DispatchQueue.main.async` guess loses the race on some launches and
    /// then never styles or aspect-locks the window at all.
    final class WindowReportingView: NSView {
        var onWindowChange: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindowChange?(window) }
        }
    }

    final class Coordinator {
        weak var window: NSWindow?
        private let lockedAspect = NSSize(width: 16, height: 9)

        func attach(to window: NSWindow) {
            guard self.window !== window else { return }
            NotificationCenter.default.removeObserver(self)
            self.window = window

            window.title = ""
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.backgroundColor = .black
            window.contentAspectRatio = lockedAspect
            Self.scheduleMenuPrune()

            let nc = NotificationCenter.default
            nc.addObserver(self,
                           selector: #selector(willEnterFullScreen),
                           name: NSWindow.willEnterFullScreenNotification,
                           object: window)
            nc.addObserver(self,
                           selector: #selector(didExitFullScreen),
                           name: NSWindow.didExitFullScreenNotification,
                           object: window)
            nc.addObserver(self,
                           selector: #selector(pruneMenus),
                           name: NSApplication.didBecomeActiveNotification,
                           object: nil)
        }

        /// SwiftUI installs Format and AppKit installs View regardless of what
        /// the app actually offers, and `CommandGroup(replacing:)` only empties
        /// them — the titles stay in the menu bar with nothing behind them.
        /// Neither holds a single item this app uses, so take them off the main
        /// menu directly.
        static func pruneDormantMenus() {
            let dormant = ["Format", "View"]
            guard let main = NSApp.mainMenu else { return }
            for title in dormant {
                while let item = main.items.first(where: { $0.title == title }) {
                    main.removeItem(item)
                }
            }
        }

        /// The menu bar is not finished when the first window attaches, and
        /// SwiftUI rebuilds it whenever command state changes, so prune now and
        /// again once it has settled.
        static func scheduleMenuPrune() {
            refreshMenuBar()
            for delay in [0.25, 1.0, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    refreshMenuBar()
                }
            }
        }

        static func refreshMenuBar() {
            pruneDormantMenus()
            DisplayMenu.shared.install()
        }

        @objc private func pruneMenus() {
            Self.scheduleMenuPrune()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        /// AppKit traps inside `-[NSWindow _adjustNeedsDisplayRegionForNewFrame:]`
        /// while leaving fullscreen if the aspect lock was dropped by assigning
        /// `NSZeroSize` on a `.fullSizeContentView` window — the exit transition
        /// then computes the restored frame from a 0:0 ratio. Resize increments
        /// are the documented way to drop an aspect ratio: setting either one
        /// clears the other.
        @objc private func willEnterFullScreen() {
            window?.contentResizeIncrements = NSSize(width: 1, height: 1)
        }

        @objc private func didExitFullScreen() {
            window?.contentAspectRatio = lockedAspect
        }
    }
}

enum FullScreen {
    static func toggle() {
        (NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first)?.toggleFullScreen(nil)
    }

    static func enterOnOther() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first else { return }
        let screens = NSScreen.screens
        guard screens.count > 1 else {
            window.toggleFullScreen(nil)
            return
        }
        let current = window.screen ?? screens.first!
        let other = screens.first(where: { $0 != current }) ?? current
        enter(on: other)
    }

    static func enter(on screen: NSScreen) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first else { return }
        let goFS = {
            var frame = window.frame
            frame.origin = screen.frame.origin
            window.setFrame(frame, display: true)
            if !window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
        }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: goFS)
        } else {
            goFS()
        }
    }
}
