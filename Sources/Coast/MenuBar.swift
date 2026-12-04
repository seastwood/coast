import AppKit

/// The menu bar icon and its menu: Enabled, the Glide and Flick sensitivity sliders, the Haptics
/// submenu, Quit.
final class MenuBar: NSObject {
    private let engine: EngineHost
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let enabledItem = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "", action: #selector(openUpdate), keyEquivalent: "")
    private var updateURL: URL?
    private var glide: SliderRow!
    private var sensitivity: SliderRow!
    private let hapticsRoot = NSMenuItem(title: "Haptics", action: nil, keyEquivalent: "")
    private let hapticsItem = NSMenuItem(title: "Trackpad haptics", action: #selector(toggleHaptics), keyEquivalent: "")
    private var hapticStrength: SliderRow!
    private var hapticDensity: SliderRow!
    private var hapticTone: SliderRow!
    private var catchStrength: SliderRow!
    private var curveItems: [DetentCurve: NSMenuItem] = [:]
    private var presetItems: [HapticPreset: NSMenuItem] = [:]
    private var styleItems: [DetentStyle: NSMenuItem] = [:]
    private var sourceItems: [(item: NSMenuItem, key: WritableKeyPath<Settings, Bool>)] = []
    private var hapticsSupported = true   // until the engine says otherwise

    // Menu bar glyph: a monochrome SF Symbol drawn as a TEMPLATE image, so the system tints it like
    // every other menu bar icon.
    private static let symbol = "cursorarrow.motionlines"

    init(engine: EngineHost) {
        self.engine = engine
        super.init()
        statusItem.button?.image = Self.icon()
        statusItem.button?.toolTip = appName

        let menu = NSMenu()
        // Header: app name + version in one plain title; the disabled item renders it in the standard
        // quiet gray.
        let header = NSMenuItem(title: "\(appName) \(appVersion)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        updateItem.target = self
        updateItem.isHidden = true   // shown only when a newer release exists
        menu.addItem(updateItem)
        menu.addItem(.separator())
        enabledItem.target = self
        menu.addItem(enabledItem)
        menu.addItem(.separator())

        let settings = Settings.shared
        glide = SliderRow(title: "Glide", low: "Short", high: "Long",
                          value: Settings.slider(friction: settings.friction)) { [weak self] t in
            Settings.shared.friction = Settings.friction(slider: t)
            self?.engine.sendSettings()
        }
        sensitivity = SliderRow(title: "Flick sensitivity", low: "Low", high: "High",
                                value: Settings.slider(minLaunchSpeed: settings.minLaunchSpeed)) { [weak self] t in
            Settings.shared.minLaunchSpeed = Settings.minLaunchSpeed(slider: t)
            self?.engine.sendSettings()
        }
        for row in [glide!, sensitivity!] {
            let item = NSMenuItem()
            item.view = row
            menu.addItem(item)
        }

        menu.addItem(.separator())
        hapticsRoot.submenu = hapticsMenu()
        menu.addItem(hapticsRoot)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refresh()
    }

    /// Haptics: an on/off switch (off by default), feel presets, strength, tone and density sliders,
    /// the curve, and which motions play haptics.
    private func hapticsMenu() -> NSMenu {
        let sub = NSMenu(title: "Haptics")
        sub.autoenablesItems = false
        hapticsItem.target = self
        sub.addItem(hapticsItem)
        sub.addItem(.separator())

        sub.addItem(Self.header("Feel"))
        for preset in HapticPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            presetItems[preset] = item
            sub.addItem(item)
        }
        sub.addItem(.separator())

        let settings = Settings.shared
        hapticStrength = SliderRow(title: "Haptic strength", low: "Light", high: "Strong",
                                   value: Settings.slider(hapticStrength: settings.hapticStrength)) { [weak self] t in
            Settings.shared.hapticStrength = Settings.hapticStrength(slider: t)
            self?.engine.sendSettings()
            self?.engine.previewHaptic()
            self?.refresh()
        }
        // Density previews one detent per notch crossed, so dragging the slider feels like the spacing.
        var lastNotch = -1
        hapticDensity = SliderRow(title: "Detent density", low: "Coarse", high: "Fine",
                                  value: Settings.slider(hapticStepPx: settings.hapticStepPx)) { [weak self] t in
            Settings.shared.hapticStepPx = Settings.hapticStepPx(slider: t)
            self?.engine.sendSettings()
            let notch = Int((t * (6 + t * 18)).rounded())
            if notch != lastNotch { lastNotch = notch; self?.engine.previewHaptic() }
            self?.refresh()
        }
        hapticTone = SliderRow(title: "Tone", low: "Soft", high: "Crisp", value: settings.hapticTone) { [weak self] t in
            Settings.shared.hapticTone = t
            self?.engine.sendSettings()
            self?.engine.previewHaptic()
            self?.refresh()
        }
        for row in [hapticStrength!, hapticTone!, hapticDensity!] {
            let item = NSMenuItem()
            item.view = row
            sub.addItem(item)
        }

        sub.addItem(.separator())
        sub.addItem(Self.header("Click style"))
        for style in DetentStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            styleItems[style] = item
            sub.addItem(item)
        }

        sub.addItem(.separator())
        sub.addItem(Self.header("Detent curve"))
        for curve in DetentCurve.allCases {
            let item = NSMenuItem(title: curve.title, action: #selector(selectCurve(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = curve.rawValue
            curveItems[curve] = item
            sub.addItem(item)
        }

        sub.addItem(.separator())
        sub.addItem(Self.header("Play haptics"))
        let sources: [(String, WritableKeyPath<Settings, Bool>)] = [
            ("While the cursor glides", \.hapticGlide),
            ("While your finger moves it", \.hapticDrag),
            ("While scrolling", \.hapticScroll),
            ("When you catch a glide or scroll", \.hapticThud),
            ("When a glide hits a screen edge", \.hapticEdge),
        ]
        for (i, (title, key)) in sources.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(toggleSource(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            sourceItems.append((item, key))
            sub.addItem(item)
        }

        // The thuds (catching the ball, hitting an edge) have their own strength, apart from the detents'.
        catchStrength = SliderRow(title: "Bump strength", low: "Light", high: "Strong",
                                  value: Settings.slider(catchStrength: settings.catchStrength)) { [weak self] t in
            Settings.shared.catchStrength = Settings.catchStrength(slider: t)
            self?.engine.sendSettings()
            self?.engine.previewThud()
        }
        let catchItem = NSMenuItem()
        catchItem.view = catchStrength
        sub.addItem(catchItem)
        return sub
    }

    /// A gray, unclickable section title.
    private static func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// The engine reports whether any trackpad has a Taptic Engine.
    func setHapticsSupported(_ ok: Bool) {
        hapticsSupported = ok
        hapticsRoot.title = ok ? "Haptics" : "Haptics (needs a Force Touch trackpad)"
        refresh()
    }

    /// The engine reports whether it could watch the trackpad.
    func setInputOK(_ ok: Bool) {
        statusItem.button?.toolTip = ok ? appName : "\(appName) (no input permission)"
    }

    /// A newer release exists: show "Update to Coast x…" under the header.
    func showUpdate(version: String, url: URL) {
        updateURL = url
        updateItem.title = "Update to \(appName) \(version)…"
        updateItem.isHidden = false
    }

    @objc private func openUpdate() {
        if let updateURL { NSWorkspace.shared.open(updateURL) }
    }

    @objc private func toggleEnabled() {
        Settings.shared.enabled.toggle()
        engine.sendSettings()
        refresh()
    }

    @objc private func toggleHaptics() {
        Settings.shared.haptics.toggle()
        engine.sendSettings()
        if Settings.shared.haptics { engine.previewHaptic() }
        refresh()
    }

    @objc private func selectCurve(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let curve = DetentCurve(rawValue: raw) else { return }
        Settings.shared.hapticCurve = curve
        engine.sendSettings()
        engine.previewCurve()
        refresh()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let preset = HapticPreset(rawValue: raw) else { return }
        let v = preset.values, s = Settings.shared
        s.hapticStyle = v.style
        s.hapticStrength = v.strength
        s.hapticTone = v.tone
        s.hapticStepPx = v.stepPx
        s.hapticCurve = v.curve
        hapticStrength.value = Settings.slider(hapticStrength: v.strength)
        hapticTone.value = v.tone
        hapticDensity.value = Settings.slider(hapticStepPx: v.stepPx)
        engine.sendSettings()
        engine.previewCurve()
        refresh()
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = DetentStyle(rawValue: raw) else { return }
        Settings.shared.hapticStyle = style
        engine.sendSettings()
        engine.previewCurve()
        refresh()
    }

    @objc private func toggleSource(_ sender: NSMenuItem) {
        guard sourceItems.indices.contains(sender.tag) else { return }
        var s = Settings.shared
        s[keyPath: sourceItems[sender.tag].key].toggle()
        engine.sendSettings()
        refresh()
    }

    @objc private func quit() {
        engine.stop()
        NSApp.terminate(nil)
    }

    /// Keeps the checkmarks, the haptics controls and the dimmed-when-off icon in sync.
    private func refresh() {
        let s = Settings.shared
        let on = s.enabled
        enabledItem.state = on ? .on : .off
        let hapticsOn = on && hapticsSupported && s.haptics
        hapticsRoot.isEnabled = on && hapticsSupported
        hapticsItem.state = s.haptics ? .on : .off
        hapticStrength?.isEnabled = hapticsOn
        hapticDensity?.isEnabled = hapticsOn
        hapticTone?.isEnabled = hapticsOn && s.hapticStyle == .push   // Tone shapes the push only
        for (style, item) in styleItems {
            item.state = s.hapticStyle == style ? .on : .off
            item.isEnabled = hapticsOn
        }
        catchStrength?.isEnabled = hapticsOn && (s.hapticThud || s.hapticEdge)
        for (curve, item) in curveItems {
            item.state = s.hapticCurve == curve ? .on : .off
            item.isEnabled = hapticsOn
        }
        let preset = HapticPreset.matching(s)
        for (p, item) in presetItems {
            item.state = p == preset ? .on : .off
            item.isEnabled = hapticsOn
        }
        for (item, key) in sourceItems {
            item.state = s[keyPath: key] ? .on : .off
            item.isEnabled = hapticsOn
        }
        statusItem.button?.alphaValue = on ? 1.0 : 0.35
    }

    private static func icon() -> NSImage {
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: appName) {
            let sized = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)) ?? img
            sized.isTemplate = true
            return sized
        }
        // Fallback: a simple trackball glyph (ring + dot). Template images are masked by alpha.
        let size: CGFloat = 18, inset: CGFloat = 2, dot: CGFloat = 4
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            NSColor.black.set()
            let ring = NSBezierPath(ovalIn: NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset))
            ring.lineWidth = 1.6
            ring.stroke()
            NSBezierPath(ovalIn: NSRect(x: size / 2 - dot / 2, y: size / 2 - dot / 2, width: dot, height: dot)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}

/// A menu row with a title, the value as a percentage, and a slider between two end labels.
private final class SliderRow: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let slider: NSSlider
    private let onChange: (Double) -> Void

    var isEnabled = true {
        didSet {
            slider.isEnabled = isEnabled
            titleLabel.textColor = isEnabled ? .labelColor : .disabledControlTextColor
            valueLabel.textColor = isEnabled ? .secondaryLabelColor : .disabledControlTextColor
        }
    }

    init(title: String, low: String, high: String, value: Double, onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        slider = NSSlider(value: value, minValue: 0, maxValue: 1, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 58))

        titleLabel.stringValue = title
        titleLabel.font = .menuFont(ofSize: 0)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        let lowLabel = NSTextField(labelWithString: low), highLabel = NSTextField(labelWithString: high)
        for l in [lowLabel, highLabel] {
            l.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
            l.textColor = .tertiaryLabelColor
        }
        highLabel.alignment = .right
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)

        // Line up with the standard items: their titles start after the checkmark column (28 pt in on
        // macOS 26 and later, 21 pt before), and their key equivalents end 6 pt from the right edge.
        let left: CGFloat, right = frame.width - 6
        if #available(macOS 26, *) { left = 28 } else { left = 21 }
        let width = right - left
        titleLabel.frame = NSRect(x: left, y: 36, width: width - 50, height: 17)
        valueLabel.frame = NSRect(x: right - 50, y: 36, width: 50, height: 17)
        slider.frame = NSRect(x: left, y: 16, width: width, height: 20)
        lowLabel.frame = NSRect(x: left, y: 2, width: width / 2, height: 14)
        highLabel.frame = NSRect(x: left + width / 2, y: 2, width: width / 2, height: 14)
        [titleLabel, valueLabel, slider, lowLabel, highLabel].forEach(addSubview)
        updateLabel()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Moves the slider without calling onChange (a preset was picked).
    var value: Double {
        get { slider.doubleValue }
        set { slider.doubleValue = newValue; updateLabel() }
    }

    @objc private func changed() {
        updateLabel()
        onChange(slider.doubleValue)
    }

    private func updateLabel() { valueLabel.stringValue = "\(Int((slider.doubleValue * 100).rounded()))%" }
}
