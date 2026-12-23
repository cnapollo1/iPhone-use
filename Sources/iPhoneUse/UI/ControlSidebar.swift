import AppKit

/// A fixed-width sibling of the phone view, so toolbar clicks and its width never
/// participate in phone coordinate conversion.
final class ControlSidebar: NSView {
    static let width: CGFloat = 196
    /// Group titles resolve through the table so a language switch can retitle
    /// existing labels without rebuilding the stack's constraint wiring.
    private static let shortcutGroups: [(title: KeyPath<StringsUI, String>, shortcuts: [ControlShortcut])] =
        [
            (\.groupNavigation, [.home, .back, .appSwitcher, .search, .power]),
            (\.groupInput, [.selectAll, .copy, .cut, .undo, .paste, .inputMethod, .enter]),
            (\.groupClipboard, [.clipboardToMac, .clipboardToPhone]),
            (\.groupSystem, [.stop, .volumeUp, .volumeDown]),
        ]

    var onAction: ((ControlShortcut) -> Void)?
    var onBackendChange: ((InputBackendKind) -> Void)?
    private let backendSelector = NSPopUpButton(frame: .zero, pullsDown: false)
    func updateBackend(_ backend: InputBackendKind) {
        backendSelector.selectItem(at: backend == .usbUserspace ? 2 : (backend == .usb ? 1 : 0))
    }
    private var buttons: [ControlShortcut: NSButton] = [:]
    private var groupLabels: [NSTextField] = []
    private let status = NSTextField(wrappingLabelWithString: StringsUI.current.statusInitial)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let stack = makeShortcutStack()
        configureStatusLabel()
        let divider = makeDivider()
        installConstraints(stack: stack, divider: divider)
    }

    func update(available: Set<ControlShortcut>, status text: String) {
        for (shortcut, button) in buttons { button.isEnabled = available.contains(shortcut) }
        status.stringValue = text
        status.toolTip = text
    }

    /// Re-applies every localized title after a language change. The status line
    /// itself is owned by PhoneControlView, which recomputes it on its next tick.
    func refreshLocalization() {
        let table = StringsUI.current
        for (index, label) in groupLabels.enumerated() {
            label.stringValue = table[keyPath: Self.shortcutGroups[index].title]
        }
        for (shortcut, button) in buttons {
            button.title = shortcut.title
            button.toolTip = shortcut.help
            button.setAccessibilityLabel(shortcut.title)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        // AppKit can invalidate beyond a view's bounds. Do not paint over the
        // adjacent phone image when redrawing the sidebar.
        dirtyRect.intersection(bounds).fill()
    }

    private func makeShortcutStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        backendSelector.addItems(withTitles: ["Bluetooth", "USB Touch", "USB Userspace"])
        backendSelector.target = self
        backendSelector.action = #selector(selectBackend(_:))
        backendSelector.setAccessibilityLabel("Input backend")
        stack.addArrangedSubview(backendSelector)
        backendSelector.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        for group in Self.shortcutGroups {
            addShortcutGroup(titleKey: group.title, shortcuts: group.shortcuts, to: stack)
        }
        return stack
    }

    private func addShortcutGroup(
        titleKey: KeyPath<StringsUI, String>, shortcuts: [ControlShortcut], to stack: NSStackView
    ) {
        let label = NSTextField(labelWithString: StringsUI.current[keyPath: titleKey])
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        stack.addArrangedSubview(label)
        groupLabels.append(label)
        var index = 0
        while index < shortcuts.count {
            let end = min(index + 2, shortcuts.count)
            let rowShortcuts = Array(shortcuts[index..<end])
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.distribution = .fillEqually
            row.spacing = 6
            row.translatesAutoresizingMaskIntoConstraints = false
            for shortcut in rowShortcuts {
                let button = makeButton(for: shortcut)
                button.heightAnchor.constraint(equalToConstant: 30).isActive = true
                row.addArrangedSubview(button)
                buttons[shortcut] = button
            }
            if rowShortcuts.count == 1 {
                row.addArrangedSubview(NSView())
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            index = end
        }
        if let lastView = stack.arrangedSubviews.last {
            stack.setCustomSpacing(16, after: lastView)
        }
    }

    private func makeButton(for shortcut: ControlShortcut) -> NSButton {
        let button = NSButton(title: shortcut.title, target: self, action: #selector(activate(_:)))
        button.tag = shortcut.rawValue
        button.bezelStyle = .rounded
        button.image = NSImage(systemSymbolName: shortcut.symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.alignment = .left
        button.font = .systemFont(ofSize: 11)
        button.toolTip = shortcut.help
        button.setAccessibilityLabel(shortcut.title)
        button.isEnabled = false
        return button
    }

    private func configureStatusLabel() {
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 4
        status.translatesAutoresizingMaskIntoConstraints = false
        addSubview(status)
    }

    private func makeDivider() -> NSBox {
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)
        return divider
    }

    private func installConstraints(stack: NSStackView, divider: NSBox) {
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            status.topAnchor.constraint(greaterThanOrEqualTo: stack.bottomAnchor, constant: 16),
            status.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
        ])
    }

    @objc private func activate(_ sender: NSButton) {
        guard let shortcut = ControlShortcut(rawValue: sender.tag) else { return }
        onAction?(shortcut)
    }

    @objc private func selectBackend(_ sender: NSPopUpButton) {
        switch sender.indexOfSelectedItem {
        case 1: onBackendChange?(.usb)
        case 2: onBackendChange?(.usbUserspace)
        default: onBackendChange?(.ble)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

enum ControlShortcut: Int, CaseIterable {
    case home, back, appSwitcher, search, power
    case selectAll, copy, cut, undo, paste, inputMethod, enter
    case clipboardToMac, clipboardToPhone
    case stop, volumeUp, volumeDown

    var title: String {
        let table = StringsUI.current
        return switch self {
        case .home: table.shortcutHome
        case .back: table.shortcutBack
        case .appSwitcher: table.shortcutAppSwitcher
        case .search: table.shortcutSearch
        case .power: table.shortcutPower
        case .selectAll: table.shortcutSelectAll
        case .copy: table.shortcutCopy
        case .cut: table.shortcutCut
        case .undo: table.shortcutUndo
        case .paste: table.shortcutPaste
        case .inputMethod: table.shortcutInputMethod
        case .enter: table.shortcutEnter
        case .clipboardToMac: table.shortcutClipboardToMac
        case .clipboardToPhone: table.shortcutClipboardToPhone
        case .stop: table.shortcutStop
        case .volumeUp: table.shortcutVolumeUp
        case .volumeDown: table.shortcutVolumeDown
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .back: "chevron.left"
        case .appSwitcher: "rectangle.stack"
        case .search: "magnifyingglass"
        case .power: "power"
        case .selectAll: "checkmark.circle"
        case .copy: "doc.on.doc"
        case .cut: "scissors"
        case .undo: "arrow.uturn.backward"
        case .paste: "doc.on.clipboard"
        case .inputMethod: "globe"
        case .enter: "return"
        case .clipboardToMac: "square.and.arrow.up"
        case .clipboardToPhone: "square.and.arrow.down"
        case .stop: "stop.circle"
        case .volumeUp: "speaker.plus"
        case .volumeDown: "speaker.minus"
        }
    }

    var help: String {
        let table = StringsUI.current
        return switch self {
        case .home: table.helpHome
        case .back: table.helpBack
        case .appSwitcher: table.helpAppSwitcher
        case .search: table.helpSearch
        case .power: table.helpPower
        case .selectAll: table.helpSelectAll
        case .copy: table.helpCopy
        case .cut: table.helpCut
        case .undo: table.helpUndo
        case .paste: table.helpPaste
        case .inputMethod: table.helpInputMethod
        case .enter: table.helpEnter
        case .clipboardToMac: table.helpClipboardToMac
        case .clipboardToPhone: table.helpClipboardToPhone
        case .stop: table.helpStop
        case .volumeUp: table.helpVolumeUp
        case .volumeDown: table.helpVolumeDown
        }
    }

    var report: ReportID {
        switch self {
        case .home, .volumeUp, .volumeDown, .power: .consumer
        case .back, .appSwitcher: .relativeMouse
        case .search, .paste, .enter, .inputMethod, .selectAll, .copy, .cut, .undo: .keyboard
        case .clipboardToMac, .clipboardToPhone, .stop: .keyboard
        }
    }

    var needsPointerGesture: Bool { self == .back || self == .appSwitcher }
    var isClipboardAction: Bool { self == .clipboardToMac || self == .clipboardToPhone }

    func isAvailable(on input: DeviceInput) -> Bool {
        guard input.isCurrentSession else { return false }
        if self == .stop { return true }
        if isClipboardAction { return false }
        if needsPointerGesture { return input.isPointerReady }
        return HIDPeripheral.shared.isReady(report: report, host: input.host, session: input.session)
    }

    func perform(on input: DeviceInput) throws {
        switch self {
        case .home: input.consumer(0x0223)
        case .back: try input.swipe(points: [(0.005, 0.5), (0.72, 0.5)], duration: 0.30)
        case .appSwitcher:
            try input.swipe(points: [(0.5, 0.984), (0.5, 0.458)], duration: 0.38, holdAtEnd: 0.70)
        case .search: try input.key("space", modifiers: ["cmd"])
        case .power: input.consumer(0x0030)
        case .selectAll: try input.key("a", modifiers: ["cmd"])
        case .copy: try input.key("c", modifiers: ["cmd"])
        case .cut: try input.key("x", modifiers: ["cmd"])
        case .undo: try input.key("z", modifiers: ["cmd"])
        case .paste: try input.key("v", modifiers: ["cmd"])
        case .inputMethod: try input.key("space", modifiers: ["ctrl"])
        case .enter: try input.key("enter", modifiers: [])
        case .clipboardToMac, .clipboardToPhone, .stop: break
        case .volumeUp: input.consumer(0x00E9)
        case .volumeDown: input.consumer(0x00EA)
        }
    }

    /// The same named keys as the HTTP/raw-keyboard path, not consumer reports
    /// borrowed from BLE. Paste sends Cmd-V only; it never reads Mac clipboard.
    var usbKey: (name: String, modifiers: [String])? {
        switch self {
        case .search: ("space", ["cmd"])
        case .selectAll: ("a", ["cmd"])
        case .copy: ("c", ["cmd"])
        case .cut: ("x", ["cmd"])
        case .undo: ("z", ["cmd"])
        case .paste: ("v", ["cmd"])
        case .inputMethod: ("space", ["ctrl"])
        case .enter: ("enter", [])
        default: nil
        }
    }

    var usbButton: USBHardwareButton? {
        switch self {
        case .home: .home
        case .power: .power
        case .volumeUp: .volumeUp
        case .volumeDown: .volumeDown
        default: nil
        }
    }

    var usbGesture: (operation: String, points: [USBTouchPoint], duration: Double)? {
        switch self {
        case .back:
            return ("swipe", [USBTouchPoint(x: 0.005, y: 0.5), USBTouchPoint(x: 0.72, y: 0.5)], 0.30)
        default:
            return nil
        }
    }

    func isAvailableUSB(
        keyboardReady: Bool, buttonsReady: Bool = false,
        clipboardReady: Bool = false, inputReady: Bool = false
    ) -> Bool {
        if self == .stop { return true }
        if isClipboardAction { return clipboardReady }
        if needsPointerGesture { return inputReady }
        return (keyboardReady && usbKey != nil) || (buttonsReady && usbButton != nil)
    }
}
