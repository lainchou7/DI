import AppKit
import Combine

/// 声音 and 显示器 are laid directly into the status menu (D-085), BetterDisplay's way:
/// a 声音 section of apps and a 显示器 section of displays, adjustable without opening
/// the windows. The windows keep what a menu row cannot hold — devices, boost, the
/// brightness keys — and open from the end of each section.
@MainActor
enum StatusMenuControls {
    static func appendSound(to menu: NSMenu, target: AnyObject, openWindow: Selector) {
        menu.addItem(disabledItem("声音"))
        let mixer = AppAudioMixer.shared
        if let tool = mixer.conflictingTool {
            menu.addItem(disabledItem("\(tool) 正在运行，DI 暂不接管 App 音量"))
        }
        if mixer.captureBlocked {
            menu.addItem(disabledItem("未获系统音频权限，请在系统设置里允许 DI"))
        }
        for app in mixer.apps {
            let row = StatusMenuSliderRow(
                icon: .application(app.icon),
                name: app.name,
                valueName: "音量",
                signal: mixer.objectWillChange,
                value: { mixer.setting(for: app.id).volume },
                level: {
                    let setting = mixer.setting(for: app.id)
                    return setting.muted
                        ? "已静音"
                        : "\(Int((setting.volume * setting.boost * 100).rounded()))%"
                },
                iconAlpha: {
                    let setting = mixer.setting(for: app.id)
                    if setting.muted { return 0.35 }
                    return app.isPlaying ? 1 : 0.7
                },
                change: { mixer.setVolume($0, for: app.id) },
                iconAction: { mixer.setMuted(!mixer.setting(for: app.id).muted, for: app.id) })
            menu.addItem(item(with: row))
        }
        if mixer.apps.isEmpty, mixer.conflictingTool == nil, !mixer.captureBlocked {
            menu.addItem(disabledItem("没有 App 在出声"))
        }
        menu.addItem(windowItem("打开声音窗口…", action: openWindow, target: target))
    }

    static func appendDisplays(to menu: NSMenu, target: AnyObject, openWindow: Selector) {
        menu.addItem(.separator())
        menu.addItem(disabledItem("显示器"))
        let brightness = DisplayBrightness.shared
        for display in brightness.displays {
            let id = display.id
            let row = StatusMenuSliderRow(
                icon: .symbol(display.symbol),
                name: display.name,
                valueName: "亮度",
                signal: brightness.objectWillChange,
                value: { brightness.displays.first(where: { $0.id == id })?.brightness ?? 0 },
                level: {
                    guard let display = brightness.displays.first(where: { $0.id == id }) else {
                        return "—"
                    }
                    return display.isKnown
                        ? "\(Int((display.brightness * 100).rounded()))%" : "—"
                },
                iconAlpha: { 1 },
                change: { brightness.setBrightness($0, for: id) },
                iconAction: nil)
            menu.addItem(item(with: row))
        }
        if brightness.displays.isEmpty {
            menu.addItem(disabledItem("没有显示器"))
        }
        menu.addItem(windowItem("打开显示器窗口…", action: openWindow, target: target))
    }

    /// A row is held by its menu item's view; nothing else needs to keep it.
    private static func item(with row: StatusMenuSliderRow) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = row
        return item
    }

    private static func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private static func windowItem(_ title: String, action: Selector, target: AnyObject)
        -> NSMenuItem
    {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        return item
    }
}

/// One row of those submenus: icon, name, live slider, level. The model can move under an
/// open menu — a monitor's DDC read landing, a mute clicked in the island — so the row
/// listens to the same signal the control page does and re-reads its closures when it
/// fires. App icons mute on click, the way the island's rows do.
final class StatusMenuSliderRow: NSView {
    enum Icon {
        case application(NSImage)
        case symbol(String)
    }

    private static let width: CGFloat = 320
    private static let height: CGFloat = 28

    private var readValue: () -> Double
    private var readLevel: () -> String
    private var readIconAlpha: () -> CGFloat
    private let change: (Double) -> Void
    private var iconAction: (() -> Void)?
    private var iconContainer: NSView?
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let levelLabel = NSTextField(labelWithString: "")
    private var cancellables: Set<AnyCancellable> = []

    init(
        icon: Icon,
        name: String,
        valueName: String,
        signal: ObservableObjectPublisher?,
        value: @escaping () -> Double,
        level: @escaping () -> String,
        iconAlpha: @escaping () -> CGFloat,
        change: @escaping (Double) -> Void,
        iconAction: (() -> Void)?
    ) {
        self.readValue = value
        self.readLevel = level
        self.readIconAlpha = iconAlpha
        self.change = change
        self.iconAction = iconAction
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))

        let iconContainer: NSView
        switch icon {
        case .application(let image):
            let sized = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            if iconAction != nil {
                let button = NSButton(image: sized, target: self, action: #selector(iconClicked))
                button.isBordered = false
                button.imagePosition = .imageOnly
                button.setAccessibilityLabel("静音 \(name)")
                iconContainer = button
            } else {
                let view = NSImageView(image: sized)
                view.imageScaling = .scaleProportionallyDown
                iconContainer = view
            }
        case .symbol(let symbolName):
            let view = NSImageView()
            view.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
            view.contentTintColor = .secondaryLabelColor
            iconContainer = view
        }
        self.iconContainer = iconContainer
        iconContainer.frame = NSRect(x: 10, y: 5, width: 18, height: 18)
        addSubview(iconContainer)

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.usesSingleLineMode = true
        nameLabel.textColor = .labelColor
        nameLabel.setAccessibilityLabel(name)

        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        slider.setAccessibilityLabel("\(name) \(valueName)")

        levelLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        levelLabel.textColor = .secondaryLabelColor
        levelLabel.alignment = .right

        let levelWidth: CGFloat = 42
        let sliderWidth: CGFloat = 118
        let levelX = Self.width - 12 - levelWidth
        let sliderX = levelX - 6 - sliderWidth
        slider.frame = NSRect(x: sliderX, y: 6, width: sliderWidth, height: 17)
        nameLabel.frame = NSRect(x: 34, y: 6, width: sliderX - 6 - 34, height: 17)
        levelLabel.frame = NSRect(x: levelX, y: 7, width: levelWidth, height: 15)
        addSubview(slider)
        addSubview(nameLabel)
        addSubview(levelLabel)

        reload()
        if let signal {
            signal.sink { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.reload() }
                }
            }
            .store(in: &cancellables)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func reload() {
        slider.doubleValue = readValue()
        levelLabel.stringValue = readLevel()
        iconContainer?.alphaValue = readIconAlpha()
    }

    @objc private func sliderChanged() {
        change(slider.doubleValue)
    }

    @objc private func iconClicked() {
        iconAction?()
    }
}
