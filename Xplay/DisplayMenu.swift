import AppKit
import Combine

/// The Display menu, built and owned in AppKit.
///
/// SwiftUI can express the checkmarked entries perfectly well, but it
/// repopulates its command menus through `NSMenuDelegate` every time they
/// open, which destroys any `NSMenuItem` carrying a custom view. Sliders in a
/// menu need `NSMenuItem.view`, so this menu has to be ours end to end.
final class DisplayMenu: NSObject, NSMenuDelegate {
    static let shared = DisplayMenu()

    private let menu = NSMenu(title: "Display")
    private let scalingMenu = NSMenu(title: "Scaling")
    private let ambientMenu = NSMenu(title: "Ambient Edges")
    private let effectMenu = NSMenu(title: "Screen Effect")
    private var displayItems: [NSMenuItem] = []
    private var displayAnchor: NSMenuItem?
    private var brightnessRow: SliderRow?
    private var contrastRow: SliderRow?
    private var subscriptions = Set<AnyCancellable>()

    private override init() {
        super.init()
        let picture = PictureSettings.shared
        picture.$brightness
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.brightnessRow?.refresh(value) }
            .store(in: &subscriptions)
        picture.$contrast
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.contrastRow?.refresh(value) }
            .store(in: &subscriptions)
    }

    /// Idempotent: puts the menu in the bar if it is not already there.
    func install() {
        guard Thread.isMainThread, let main = NSApp.mainMenu else { return }
        guard !main.items.contains(where: { $0.submenu === menu }) else { return }
        build()
        let item = NSMenuItem()
        item.title = "Display"
        item.submenu = menu
        let index = main.items.firstIndex { $0.title == "Window" } ?? main.items.count
        main.insertItem(item, at: index)
    }

    // MARK: - Construction

    private func build() {
        guard menu.items.isEmpty else { return }
        menu.delegate = self
        menu.autoenablesItems = false

        add(to: menu, title: "Toggle Full Screen", action: #selector(toggleFullScreen),
            key: "f", modifiers: [.command])
        displayAnchor = add(to: menu, title: "Full Screen on Other Display",
                            action: #selector(fullScreenOther),
                            key: "f", modifiers: [.command, .shift])

        // Per-display entries are rebuilt on open, since screens come and go;
        // they slot in directly after the anchor, with a single separator
        // below them rather than one on each side.
        menu.addItem(.separator())

        for mode in ScalingMode.allCases {
            let item = add(to: scalingMenu, title: mode.label, action: #selector(pickScaling))
            item.representedObject = mode.rawValue
        }
        for level in AmbientLevel.allCases {
            let item = add(to: ambientMenu, title: level.label, action: #selector(pickAmbient))
            item.representedObject = level.rawValue
        }
        for effect in ScreenEffect.allCases {
            let item = add(to: effectMenu, title: effect.label, action: #selector(pickEffect))
            item.representedObject = effect.rawValue
        }
        addSubmenu(scalingMenu, title: "Scaling")
        addSubmenu(ambientMenu, title: "Ambient Edges")
        addSubmenu(effectMenu, title: "Screen Effect")

        menu.addItem(.separator())

        let settings = PictureSettings.shared
        let brightness = SliderRow(
            title: "Brightness",
            range: PictureSettings.brightnessRange,
            value: settings.brightness,
            format: { String(format: "%+.0f%%", $0 * 100) },
            onChange: { settings.brightness = $0 }
        )
        let contrast = SliderRow(
            title: "Contrast",
            range: PictureSettings.contrastRange,
            value: settings.contrast,
            format: { String(format: "%.0f%%", $0 * 100) },
            onChange: { settings.contrast = $0 }
        )
        brightnessRow = brightness
        contrastRow = contrast

        let brightnessItem = NSMenuItem()
        brightnessItem.view = brightness
        menu.addItem(brightnessItem)

        let contrastItem = NSMenuItem()
        contrastItem.view = contrast
        menu.addItem(contrastItem)

        add(to: menu, title: "Reset Picture", action: #selector(resetPicture),
            key: "0", modifiers: [.command, .option])
    }

    @discardableResult
    private func add(to target: NSMenu, title: String, action: Selector,
                     key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.isEnabled = true
        target.addItem(item)
        return item
    }

    private func addSubmenu(_ submenu: NSMenu, title: String) {
        let item = NSMenuItem()
        item.title = title
        item.submenu = submenu
        menu.addItem(item)
    }

    // MARK: - State

    /// Checkmarks, the live screen list and the slider positions are all
    /// refreshed here rather than tracked, so the menu cannot go stale.
    func menuNeedsUpdate(_ updated: NSMenu) {
        guard updated === menu else { return }
        let settings = DisplaySettings.shared

        for item in scalingMenu.items {
            item.state = (item.representedObject as? String) == settings.scaling.rawValue ? .on : .off
        }
        for item in ambientMenu.items {
            item.state = (item.representedObject as? String) == settings.ambient.rawValue ? .on : .off
        }
        for item in effectMenu.items {
            item.state = (item.representedObject as? String) == settings.effect.rawValue ? .on : .off
        }

        brightnessRow?.refresh(PictureSettings.shared.brightness)
        contrastRow?.refresh(PictureSettings.shared.contrast)
        menu.items.last?.isEnabled = PictureSettings.shared.isAdjusted

        rebuildDisplayList()
    }

    private func rebuildDisplayList() {
        for item in displayItems { menu.removeItem(item) }
        displayItems.removeAll()
        let screens = NSScreen.screens
        guard screens.count > 1, let anchorItem = displayAnchor,
              let anchor = menu.items.firstIndex(of: anchorItem)
        else { return }
        for (offset, screen) in screens.enumerated() {
            let item = NSMenuItem(title: "Full Screen on \(screen.localizedName)",
                                  action: #selector(fullScreenOnDisplay),
                                  keyEquivalent: "")
            item.target = self
            item.tag = offset
            menu.insertItem(item, at: anchor + 1 + offset)
            displayItems.append(item)
        }
    }

    // MARK: - Actions

    @objc private func toggleFullScreen() { FullScreen.toggle() }
    @objc private func fullScreenOther() { FullScreen.enterOnOther() }

    @objc private func fullScreenOnDisplay(_ sender: NSMenuItem) {
        let screens = NSScreen.screens
        guard sender.tag < screens.count else { return }
        FullScreen.enter(on: screens[sender.tag])
    }

    @objc private func pickScaling(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ScalingMode(rawValue: raw) else { return }
        DisplaySettings.shared.scaling = mode
    }

    @objc private func pickAmbient(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let level = AmbientLevel(rawValue: raw) else { return }
        DisplaySettings.shared.ambient = level
    }

    @objc private func pickEffect(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let effect = ScreenEffect(rawValue: raw) else { return }
        DisplaySettings.shared.effect = effect
    }

    @objc private func resetPicture() { PictureSettings.shared.reset() }
}
