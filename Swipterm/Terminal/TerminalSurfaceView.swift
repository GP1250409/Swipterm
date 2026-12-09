import GameController
import GhosttyTerminal
import SwiftUI
import UIKit

struct TerminalSurfaceView: View {
    let surfaceView: SurfaceView
    let state: TerminalViewState
    let isActive: Bool
    let isVisible: Bool
    let keyboardShortcutOrder: KeyboardShortcutOrder

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Representable(
            surfaceView: surfaceView,
            isActive: isActive,
            isVisible: isVisible
        )
        .onChangeCompat(of: keyboardShortcutOrder, initial: true) { order in
            surfaceView.setKeyboardShortcutOrder(order)
        }
        .onChangeCompat(of: colorScheme, initial: true) { colorScheme in
            state.adopt(colorScheme: colorScheme)
        }
    }

    private struct Representable: UIViewRepresentable {
        let surfaceView: SurfaceView
        let isActive: Bool
        let isVisible: Bool

        func makeUIView(context _: Context) -> HostContainerView {
            let host = HostContainerView()
            host.attach(surfaceView)
            return host
        }

        func updateUIView(_ host: HostContainerView, context _: Context) {
            host.attach(surfaceView)
            surfaceView.setSurfaceVisible(isVisible)
            surfaceView.syncFocus(isActive: isActive && isVisible)
        }

        static func dismantleUIView(_ host: HostContainerView, coordinator _: ()) {
            host.detachIfOwned()
        }
    }

    final class HostContainerView: UIView {
        private weak var attachedSurface: SurfaceView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        func attach(_ surface: SurfaceView) {
            guard surface.superview !== self else {
                attachedSurface = surface
                return
            }
            surface.removeFromSuperview()
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: trailingAnchor),
                surface.topAnchor.constraint(equalTo: topAnchor),
                surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            attachedSurface = surface
        }

        func detachIfOwned() {
            guard let surface = attachedSurface else { return }
            if surface.superview === self {
                surface.setSurfaceVisible(false)
                surface.removeFromSuperview()
            }
            attachedSurface = nil
        }
    }

    final class SurfaceView: UITerminalView {
        private static let accessoryShortcutActionID = UIAction.Identifier("swipterm.accessory.shortcut")
        private static let functionPageLabel = "Fn"
        private static let normalPageLabel = "ABC"
        private static let functionKeys: [TerminalKey] = [
            .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12,
        ]
        private static let functionKeysByLabel: [String: TerminalKey] = Dictionary(
            uniqueKeysWithValues: functionKeys.enumerated().map { ("F\($0.offset + 1)", $0.element) }
        )
        private static let accessoryPasteActionID = UIAction.Identifier("swipterm.accessory.paste")
        private static let accessoryArrowDownActionID = UIAction.Identifier("swipterm.accessory.arrowDown")
        private static let accessoryPreKeyActionID = UIAction.Identifier("swipterm.accessory.preKey")
        private static let accessoryPostKeyActionID = UIAction.Identifier("swipterm.accessory.postKey")
        private static let touchPasteActionID = UIAction.Identifier("terminal.paste")
        private static let documentAnchorLength = 1
        private static let modifierKeyCodes: Set<UIKeyboardHIDUsage> = [
            .keyboardLeftControl, .keyboardRightControl,
            .keyboardLeftShift, .keyboardRightShift,
            .keyboardLeftAlt, .keyboardRightAlt,
            .keyboardLeftGUI, .keyboardRightGUI,
            .keyboardCapsLock,
        ]
        private static let modifierAccessoryLabels: Set<String> = Set([
            TerminalInputAccessoryItem.ctrl.title,
            TerminalInputAccessoryItem.alt.title,
            TerminalInputAccessoryItem.command.title,
        ].compactMap(\.self))
        private static let arrowAccessoryKeys: [String: TerminalKey] = Dictionary(uniqueKeysWithValues: [
            (TerminalInputAccessoryItem.arrowLeft.title, TerminalKey.arrowLeft),
            (TerminalInputAccessoryItem.arrowUp.title, TerminalKey.arrowUp),
            (TerminalInputAccessoryItem.arrowDown.title, TerminalKey.arrowDown),
            (TerminalInputAccessoryItem.arrowRight.title, TerminalKey.arrowRight),
        ].compactMap { title, key in title.map { ($0, key) } })

        var pasteStaging: HostPasteStaging!
        var onPasteFailure: ((any Error) -> Void)?

        private var interceptedPresses: Set<UIPress> = []
        private var wantsFocus = false
        private var needsFocusSync = false
        private var lastDirectTapPoint: CGPoint?
        private var keyboardShortcutOrder = KeyboardShortcutOrder()
        private var accessoryPage: KeyboardShortcutOrder.Page = .standard
        private var accessoryArrowRepeatTask: Task<Void, Never>?
        private var accessoryArrowDidRepeat = false
        private var accessoryDisplayLink: CADisplayLink?
        private var accessoryDisplayProxy: AccessorySpringDisplayProxy?
        private var accessoryLastTick: CFTimeInterval = 0
        private var accessorySpringEntries: [AccessorySpringEntry] = []
        private var floatingCursorAnchor: CGPoint?
        private var floatingCursorModifiers: TerminalInputModifiers?
        private var floatingCursorDidMove = false
        private lazy var dropHandler = SurfaceDropDelegate(surfaceView: self)

        private weak var systemInputDelegate: (any UITextInputDelegate)?
        private let superInputDelegate = SuperInputDelegate()
        private var isRoutingToSuperInput = false
        private var document = "\n"
        private var markedRange: NSRange?
        private var selection = NSRange(location: 1, length: 0)
        private var typedText = ""

        init(state: TerminalViewState, delegate: TerminalExtras) {
            super.init(frame: .zero)
            _ = SoftwareKeyboardTracker.shared
            for interaction in interactions where interaction is UIDropInteraction {
                removeInteraction(interaction)
            }
            addInteraction(UIDropInteraction(delegate: dropHandler))
            NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidChange), name: .GCKeyboardDidConnect, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidChange), name: .GCKeyboardDidDisconnect, object: nil)
            controller = state.controller
            configuration = state.configuration
            self.delegate = delegate
            var accessoryStyle = inputAccessoryStyle
            let originalKeyBackground = accessoryStyle.regularBackground
            accessoryStyle.regularBackground = UIColor { traits in
                if traits.userInterfaceStyle == .dark {
                    return UIColor(red: 96.0 / 255, green: 100.0 / 255, blue: 109.0 / 255, alpha: 1)
                }
                return originalKeyBackground.resolvedColor(with: traits)
            }
            inputAccessoryStyle = accessoryStyle
            refreshAccessoryItems()
        }

        private static func shortcutItem(_ label: String) -> TerminalInputAccessoryItem {
            // Never fall back to typing the label if Ghostty changes its button hierarchy.
            .symbol("", presentation: .text(label))
        }

        func setKeyboardShortcutOrder(_ order: KeyboardShortcutOrder) {
            guard keyboardShortcutOrder != order else { return }
            keyboardShortcutOrder = order
            refreshAccessoryItems()
        }

        private func refreshAccessoryItems() {
            let keys = keyboardShortcutOrder.keys(on: accessoryPage)
            let items: [TerminalInputAccessoryItem]
            switch accessoryPage {
            case .standard:
                let itemsByTitle = Dictionary(
                    TerminalInputAccessoryItem.defaultItems.compactMap { item in item.title.map { ($0, item) } },
                    uniquingKeysWith: { first, _ in first }
                )
                items = [Self.shortcutItem(Self.functionPageLabel)] + keys.compactMap { itemsByTitle[$0] }
            case .function:
                items = [Self.shortcutItem(Self.normalPageLabel)] + keys.map { Self.shortcutItem($0) }
            }
            guard inputAccessoryItems != items else { return }
            inputAccessoryItems = items
            // Both pages keep the page switch at the start of the scrollable row.
            if let bar = super.inputAccessoryView {
                scrollAccessoryToStart(in: bar)
            }
        }

        private func selectAccessoryPage(functions: Bool) {
            accessoryPage = functions ? .function : .standard
            refreshAccessoryItems()
        }

        private func scrollAccessoryToStart(in view: UIView) {
            if let scrollView = view as? UIScrollView {
                scrollView.setContentOffset(CGPoint(x: -scrollView.adjustedContentInset.left, y: scrollView.contentOffset.y), animated: false)
                return
            }
            for child in view.subviews {
                scrollAccessoryToStart(in: child)
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        func syncFocus(isActive: Bool) {
            let changed = wantsFocus != isActive
            wantsFocus = isActive
            guard changed else { return }
            needsFocusSync = true
            guard window != nil else { return }
            applyPendingFocusSync()
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil {
                accessoryArrowRepeatTask?.cancel()
                accessoryArrowRepeatTask = nil
                accessoryArrowDidRepeat = false
                pauseAccessorySprings()
                floatingCursorAnchor = nil
                floatingCursorModifiers = nil
                floatingCursorDidMove = false
                if wantsFocus, isFirstResponder {
                    needsFocusSync = true
                }
            }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, needsFocusSync {
                applyPendingFocusSync()
            }
        }

        private func applyPendingFocusSync() {
            // A keyboard hide posted while SwiftUI is updating the hosting view leaves that view laid out
            // with the old keyboard height as a fixed bottom edge, which ignoresSafeArea cannot extend past.
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, needsFocusSync else { return }
                needsFocusSync = false
                guard wantsFocus != isFirstResponder else { return }
                _ = wantsFocus ? becomeFirstResponder() : resignFirstResponder()
            }
        }

        override var canBecomeFirstResponder: Bool {
            wantsFocus && super.canBecomeFirstResponder
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned {
                accessoryArrowRepeatTask?.cancel()
                accessoryArrowRepeatTask = nil
                accessoryArrowDidRepeat = false
                pauseAccessorySprings()
                floatingCursorAnchor = nil
                floatingCursorModifiers = nil
                floatingCursorDidMove = false
                dropTypedText()
            }
            return resigned
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touches.contains(where: { $0.type == .indirectPointer }) {
                forgetTypedText()
            }
            if (event?.touches(for: self) ?? touches).count == 1,
               let touch = touches.first,
               touch.type == .direct
            {
                lastDirectTapPoint = touch.location(in: self)
            } else {
                lastDirectTapPoint = nil
            }
            super.touchesBegan(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if lastDirectTapPoint != nil,
               (event?.touches(for: self) ?? touches).count == 1,
               let touch = touches.first,
               touch.type == .direct
            {
                lastDirectTapPoint = touch.location(in: self)
            } else {
                lastDirectTapPoint = nil
            }
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            lastDirectTapPoint = nil
            super.touchesCancelled(touches, with: event)
        }

        override func toggleSoftwareKeyboard() {
            guard wantsFocus else { return }
            forgetTypedText()
            let tapPoint = lastDirectTapPoint
            lastDirectTapPoint = nil
            let isKeyboardVisible = isFirstResponder && SoftwareKeyboardTracker.shared.isOnScreen
            if isMouseCaptured, let tapPoint {
                let caret = super.caretRect(for: super.beginningOfDocument)
                let isOnCaretRow: Bool = if caret.height > 0,
                                            let tapCell = viewportCell(at: tapPoint),
                                            let caretCell = viewportCell(at: CGPoint(x: caret.midX, y: caret.midY))
                {
                    tapCell.row == caretCell.row
                } else {
                    caret.height > 0 && tapPoint.y >= caret.minY && tapPoint.y <= caret.maxY
                }
                if isOnCaretRow {
                    if !isKeyboardVisible {
                        setSoftwareKeyboardVisible(true)
                    }
                    return
                }
            }
            setSoftwareKeyboardVisible(!isKeyboardVisible)
        }

        private func setSoftwareKeyboardVisible(_ visible: Bool) {
            if visible {
                if !isFirstResponder {
                    _ = becomeFirstResponder()
                } else if !SoftwareKeyboardTracker.shared.isOnScreen, GCKeyboard.coalesced == nil {
                    _ = resignFirstResponder()
                    _ = becomeFirstResponder()
                }
            } else if isFirstResponder {
                _ = resignFirstResponder()
            }
        }

        override var inputAccessoryItems: [TerminalInputAccessoryItem] {
            didSet {
                if let bar = super.inputAccessoryView {
                    rebindAccessoryButtons(in: bar)
                }
            }
        }

        override var inputAccessoryView: UIView? {
            if GCKeyboard.coalesced != nil {
                return nil
            }
            let bar = super.inputAccessoryView
            if let bar {
                rebindAccessoryButtons(in: bar)
            }
            return bar
        }

        @objc private func hardwareKeyboardDidChange() {
            reloadInputViews()
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)) {
                return HostPasteStaging.hasPasteboardContent()
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_: Any?) {
            if markedTextRange != nil {
                unmarkText()
            }
            forgetTypedText()
            let pasteboard = UIPasteboard.general
            let sources = pasteboard.itemProviders.compactMap(HostPasteStaging.Source.init(provider:))
            if !sources.isEmpty {
                receive(sources)
                return
            }

            let fileURLs = HostPasteStaging.fileURLs(in: pasteboard)
            if !fileURLs.isEmpty {
                receive(fileURLs.map(HostPasteStaging.Source.file))
                return
            }

            if let text = HostPasteStaging.plainText(
                string: pasteboard.hasStrings ? pasteboard.string : nil,
                urls: pasteboard.hasURLs ? (pasteboard.urls ?? []) : []
            ) {
                _ = pasteWithProtection(text: text)
            }
        }

        fileprivate func receive(_ sources: [HostPasteStaging.Source]) {
            let progress = Progress()
            let alert = TransferProgressAlert(progress: progress)
            alert.present(from: self)
            pasteStaging.stage(sources, progress: progress) { [weak self] result in
                Task {
                    await alert.dismiss()
                    guard let self, !progress.isCancelled else { return }
                    do {
                        guard let paths = try result.get() else { return }
                        self.forgetTypedText()
                        _ = self.paste(text: paths)
                    } catch {
                        self.onPasteFailure?(error)
                    }
                }
            }
        }

        override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
            rewireTouchPasteMenu(super.touchMenuItems(for: context))
        }

        override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
            rewireTouchPasteMenu(super.touchSelectionMenuItems(for: context))
        }

        private func rewireTouchPasteMenu(_ elements: [UIMenuElement]) -> [UIMenuElement] {
            elements.map { element in
                if let action = element as? UIAction, action.identifier == Self.touchPasteActionID {
                    return UIAction(
                        title: action.title,
                        image: action.image,
                        identifier: action.identifier,
                        attributes: action.attributes
                    ) { [weak self] _ in
                        self?.paste(nil)
                    }
                }
                if let menu = element as? UIMenu {
                    return menu.replacingChildren(rewireTouchPasteMenu(menu.children))
                }
                return element
            }
        }

        private func handleAccessoryShortcut(_ label: String, button: UIButton) {
            switch label {
            case Self.functionPageLabel, Self.normalPageLabel:
                // Rebuilding the bar removes the tapped key. Show its press before switching.
                let delay = accessoryPressTimeRemaining(for: button)
                if delay > 0 {
                    Task { [weak self, weak button] in
                        try? await Task.sleep(seconds: delay)
                        guard !Task.isCancelled, let self, button?.window != nil else { return }
                        selectAccessoryPage(functions: label == Self.functionPageLabel)
                    }
                } else {
                    selectAccessoryPage(functions: label == Self.functionPageLabel)
                }
            default:
                guard let key = Self.functionKeysByLabel[label] else { return }
                if markedTextRange != nil {
                    unmarkText()
                }
                _ = withSuperInput { _ = sendKey(key) }
                forgetTypedText()
            }
        }

        private let accessoryImpact = UIImpactFeedbackGenerator(style: .soft)

        private static let accessoryMinimumPressDuration: TimeInterval = 0.10

        private struct AccessoryJellySpring: Sendable {
            var x: CGFloat
            var v: CGFloat = 0
            var target: CGFloat
            let omega: CGFloat
            let zeta: CGFloat

            mutating func step(dt: CGFloat) {
                let k = omega * omega
                let c = 2 * zeta * omega
                let n = max(1, Int(ceil(dt / 0.002)))
                let h = dt / CGFloat(n)
                for _ in 0..<n {
                    let x1 = x
                    let v1 = v
                    let a1 = -k * (x1 - target) - c * v1

                    let x2 = x1 + 0.5 * h * v1
                    let v2 = v1 + 0.5 * h * a1
                    let a2 = -k * (x2 - target) - c * v2

                    let x3 = x1 + 0.5 * h * v2
                    let v3 = v1 + 0.5 * h * a2
                    let a3 = -k * (x3 - target) - c * v3

                    let x4 = x1 + h * v3
                    let v4 = v1 + h * a3
                    let a4 = -k * (x4 - target) - c * v4

                    x += (h / 6) * (v1 + 2 * v2 + 2 * v3 + v4)
                    v += (h / 6) * (a1 + 2 * a2 + 2 * a3 + a4)
                }
            }

            var isSettled: Bool {
                abs(x - target) < 0.0008 && abs(v) < 0.002
            }
        }

        private final class AccessoryPressedFill: UIView {
            var pressedAt: CFTimeInterval?
            var releaseTask: Task<Void, Never>?
            var isPressed = false
            var dragOriginInSuperview: CGPoint?
            var pressSpring = AccessoryJellySpring(x: 1, target: 1, omega: 16, zeta: 0.60)
            var stretchXSpring = AccessoryJellySpring(x: 1, target: 1, omega: 17, zeta: 0.42)
            var stretchYSpring = AccessoryJellySpring(x: 1, target: 1, omega: 12, zeta: 0.34)
            var slideXSpring = AccessoryJellySpring(x: 0, target: 0, omega: 17, zeta: 0.42)
            var slideYSpring = AccessoryJellySpring(x: 0, target: 0, omega: 12, zeta: 0.34)
            var fillSpring = AccessoryJellySpring(x: 0, target: 0, omega: 24, zeta: 1.0)

            var allSettled: Bool {
                pressSpring.isSettled &&
                    stretchXSpring.isSettled &&
                    stretchYSpring.isSettled &&
                    slideXSpring.isSettled &&
                    slideYSpring.isSettled &&
                    fillSpring.isSettled
            }

            func resetToRest() {
                isPressed = false
                pressedAt = nil
                dragOriginInSuperview = nil
                pressSpring.x = 1; pressSpring.v = 0; pressSpring.target = 1
                stretchXSpring.x = 1; stretchXSpring.v = 0; stretchXSpring.target = 1
                stretchYSpring.x = 1; stretchYSpring.v = 0; stretchYSpring.target = 1
                slideXSpring.x = 0; slideXSpring.v = 0; slideXSpring.target = 0
                slideYSpring.x = 0; slideYSpring.v = 0; slideYSpring.target = 0
                fillSpring.x = 0; fillSpring.v = 0; fillSpring.target = 0
            }
        }

        @MainActor
        private final class AccessorySpringEntry {
            weak var button: UIButton?
            weak var fill: AccessoryPressedFill?

            init(button: UIButton, fill: AccessoryPressedFill) {
                self.button = button
                self.fill = fill
            }
        }

        @MainActor
        private final class AccessorySpringDisplayProxy: NSObject {
            weak var owner: SurfaceView?

            init(owner: SurfaceView) {
                self.owner = owner
            }

            @objc func tick(_ link: CADisplayLink) {
                guard let owner else {
                    link.invalidate()
                    return
                }
                owner.stepAccessorySprings(link)
            }
        }

        private func pressedFill(for button: UIButton) -> AccessoryPressedFill {
            if let fill = button.subviews.first(where: { $0 is AccessoryPressedFill }) as? AccessoryPressedFill {
                return fill
            }
            let fill = AccessoryPressedFill()
            fill.isUserInteractionEnabled = false
            fill.isAccessibilityElement = false
            fill.alpha = 0
            // An opaque fill gives the pressed cap a distinct color without
            // replacing Ghostty's normal, active, or locked modifier colors.
            fill.backgroundColor = UIColor { traits in
                if traits.userInterfaceStyle == .dark {
                    return UIColor(red: 0.26, green: 0.27, blue: 0.30, alpha: 1)
                }
                return UIColor(red: 0.66, green: 0.67, blue: 0.71, alpha: 1)
            }
            fill.translatesAutoresizingMaskIntoConstraints = false
            button.insertSubview(fill, at: 0)
            NSLayoutConstraint.activate([
                fill.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                fill.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                fill.topAnchor.constraint(equalTo: button.topAnchor),
                fill.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            ])
            return fill
        }

        private func bindAccessoryPressFeedback(to button: UIButton) {
            // Target-action is separate from the UIActions that route terminal input.
            guard button.actions(forTarget: self, forControlEvent: .touchDown)?
                .contains(NSStringFromSelector(#selector(accessoryPressBegan(_:forEvent:)))) != true else { return }
            button.addTarget(self, action: #selector(accessoryPressBegan(_:forEvent:)), for: .touchDown)
            button.addTarget(self, action: #selector(accessoryPressReentered(_:forEvent:)), for: .touchDragEnter)
            button.addTarget(self, action: #selector(accessoryPressDragged(_:forEvent:)), for: .touchDragInside)
            button.addTarget(self, action: #selector(accessoryPressEnded(_:)), for: .touchUpInside)
            button.addTarget(self, action: #selector(accessoryPressCancelled(_:)),
                             for: [.touchUpOutside, .touchCancel, .touchDragExit])
            if button.gestureRecognizers?.contains(where: { $0 is UIHoverGestureRecognizer }) != true {
                let hover = UIHoverGestureRecognizer(target: self, action: #selector(accessoryHoverChanged(_:)))
                button.addGestureRecognizer(hover)
            }
        }

        @objc private func accessoryPressBegan(_ button: UIButton, forEvent event: UIEvent) {
            accessoryImpact.impactOccurred(intensity: 0.55)
            let origin = event.touches(for: button)?.first?.location(in: button.superview)
            beginAccessoryPress(button, originInSuperview: origin)
        }

        @objc private func accessoryPressReentered(_ button: UIButton, forEvent event: UIEvent) {
            let origin = event.touches(for: button)?.first?.location(in: button.superview)
            beginAccessoryPress(button, originInSuperview: origin)
        }

        @objc private func accessoryPressDragged(_ button: UIButton, forEvent event: UIEvent) {
            let fill = pressedFill(for: button)
            guard fill.isPressed,
                  !UIAccessibility.isReduceMotionEnabled,
                  let container = button.superview,
                  let point = event.touches(for: button)?.first?.location(in: container)
            else { return }
            let origin = fill.dragOriginInSuperview ?? point
            fill.dragOriginInSuperview = origin
            fill.slideXSpring.target = max(-4.5, min(4.5, (point.x - origin.x) * 0.22))
            fill.slideYSpring.target = max(-4.5, min(4.5, (point.y - origin.y) * 0.22))
            registerAccessorySpring(button: button, fill: fill)
        }

        @objc private func accessoryHoverChanged(_ recognizer: UIHoverGestureRecognizer) {
            guard let button = recognizer.view as? UIButton,
                  let container = button.superview
            else { return }
            let fill = pressedFill(for: button)
            guard !fill.isPressed else { return }
            switch recognizer.state {
            case .began, .changed:
                guard !UIAccessibility.isReduceMotionEnabled else { return }
                let point = recognizer.location(in: container)
                let halfW = max(1, button.bounds.width * 0.5)
                let halfH = max(1, button.bounds.height * 0.5)
                let nx = max(-1, min(1, (point.x - button.center.x) / halfW))
                let ny = max(-1, min(1, (point.y - button.center.y) / halfH))
                fill.slideXSpring.target = nx * 4.0
                fill.slideYSpring.target = ny * 4.0
                configureAccessoryShadowLayer(for: button, fill: fill)
                registerAccessorySpring(button: button, fill: fill)
            case .ended, .cancelled:
                fill.slideXSpring.target = 0
                fill.slideYSpring.target = 0
                registerAccessorySpring(button: button, fill: fill)
            default:
                break
            }
        }

        private func beginAccessoryPress(_ button: UIButton, originInSuperview: CGPoint?) {
            let fill = pressedFill(for: button)
            fill.releaseTask?.cancel()
            fill.releaseTask = nil
            fill.pressedAt = CACurrentMediaTime()
            fill.dragOriginInSuperview = originInSuperview
            animateAccessoryPress(button, pressed: true)
        }

        private func accessoryPressTimeRemaining(for button: UIButton) -> TimeInterval {
            guard let start = pressedFill(for: button).pressedAt else { return 0 }
            return max(0, Self.accessoryMinimumPressDuration - (CACurrentMediaTime() - start))
        }

        @objc private func accessoryPressEnded(_ button: UIButton) {
            let fill = pressedFill(for: button)
            fill.releaseTask?.cancel()
            let delay = accessoryPressTimeRemaining(for: button)
            guard delay > 0 else {
                accessoryPressCancelled(button)
                return
            }
            // Delay only the visuals, not the terminal input on touch-up.
            fill.releaseTask = Task { [weak self, weak button, weak fill] in
                try? await Task.sleep(seconds: delay)
                guard !Task.isCancelled, let self, let button, let fill else { return }
                fill.releaseTask = nil
                fill.pressedAt = nil
                animateAccessoryPress(button, pressed: false)
            }
        }

        @objc private func accessoryPressCancelled(_ button: UIButton) {
            let fill = pressedFill(for: button)
            fill.releaseTask?.cancel()
            fill.releaseTask = nil
            fill.pressedAt = nil
            animateAccessoryPress(button, pressed: false)
        }

        private func configureAccessoryShadowLayer(for button: UIButton, fill: AccessoryPressedFill) {
            let layer = button.layer
            fill.layer.cornerRadius = layer.cornerRadius
            fill.layer.cornerCurve = layer.cornerCurve
            let isDark = button.traitCollection.userInterfaceStyle == .dark
            // Ghostty clips its key caps by default. Let the shadow extend outside
            // the cap, but leave the scroll view and accessory bar clipping intact.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.masksToBounds = false
            layer.shadowColor = (isDark ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.13, alpha: 1)).cgColor
            layer.shadowOffset = CGSize(width: 0, height: isDark ? 1 : 2)
            layer.shadowRadius = isDark ? 4 : 3
            layer.shadowPath = UIBezierPath(roundedRect: button.bounds, cornerRadius: layer.cornerRadius).cgPath
            CATransaction.commit()
        }

        private func animateAccessoryPress(_ button: UIButton, pressed: Bool) {
            let fill = pressedFill(for: button)
            fill.isPressed = pressed
            configureAccessoryShadowLayer(for: button, fill: fill)

            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            let isDark = button.traitCollection.userInterfaceStyle == .dark
            let maxOpacity: Float = isDark ? 0.64 : 0.46

            if reduceMotion {
                fill.resetToRest()
                fill.isPressed = pressed
                fill.alpha = pressed ? 1 : 0
                button.transform = .identity
                button.layer.zPosition = 0
                button.layer.shadowOpacity = pressed ? maxOpacity : 0
                return
            }

            if pressed {
                // Change the cap color immediately on touch-down, even for very quick taps.
                fill.fillSpring.x = 1
                fill.fillSpring.v = 0
                fill.fillSpring.target = 1
                fill.alpha = 1
                button.layer.zPosition = 5
                button.layer.shadowOpacity = maxOpacity

                fill.pressSpring.target = 1.20
                fill.stretchXSpring.target = 1.07
                fill.stretchYSpring.target = 0.93
            } else {
                fill.dragOriginInSuperview = nil
                fill.fillSpring.target = 0
                fill.pressSpring.target = 1.0
                fill.stretchXSpring.target = 1.0
                fill.stretchYSpring.target = 1.0
                fill.slideXSpring.target = 0
                fill.slideYSpring.target = 0
            }

            registerAccessorySpring(button: button, fill: fill)
        }

        private func registerAccessorySpring(button: UIButton, fill: AccessoryPressedFill) {
            if !accessorySpringEntries.contains(where: { $0.button === button && $0.fill === fill }) {
                accessorySpringEntries.append(AccessorySpringEntry(button: button, fill: fill))
            }
            if accessoryDisplayLink == nil {
                let proxy = AccessorySpringDisplayProxy(owner: self)
                let link = CADisplayLink(target: proxy, selector: #selector(AccessorySpringDisplayProxy.tick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                accessoryDisplayProxy = proxy
                accessoryDisplayLink = link
                accessoryLastTick = CACurrentMediaTime()
            } else if accessoryDisplayLink?.isPaused == true {
                accessoryLastTick = CACurrentMediaTime()
                accessoryDisplayLink?.isPaused = false
            }
        }

        private func stepAccessorySprings(_ link: CADisplayLink) {
            let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
            let dt = CGFloat(min(0.05, max(1.0 / 240.0, now - accessoryLastTick)))
            accessoryLastTick = now

            var remaining: [AccessorySpringEntry] = []
            remaining.reserveCapacity(accessorySpringEntries.count)

            for entry in accessorySpringEntries {
                guard let button = entry.button, let fill = entry.fill, button.window != nil else { continue }
                fill.pressSpring.step(dt: dt)
                fill.stretchXSpring.step(dt: dt)
                fill.stretchYSpring.step(dt: dt)
                fill.slideXSpring.step(dt: dt)
                fill.slideYSpring.step(dt: dt)
                fill.fillSpring.step(dt: dt)

                let fillAlpha = max(0, min(1, fill.fillSpring.x))
                let isDark = button.traitCollection.userInterfaceStyle == .dark
                let maxOpacity: Float = isDark ? 0.64 : 0.46

                fill.alpha = fillAlpha
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                button.layer.shadowOpacity = maxOpacity * Float(fillAlpha)
                button.layer.zPosition = (fill.isPressed || abs(fill.pressSpring.x - 1) > 0.01 || fillAlpha > 0.05) ? 5 : 0
                CATransaction.commit()

                let sx = fill.pressSpring.x * fill.stretchXSpring.x
                let sy = fill.pressSpring.x * fill.stretchYSpring.x
                button.transform = CGAffineTransform(translationX: fill.slideXSpring.x, y: fill.slideYSpring.x)
                    .scaledBy(x: sx, y: sy)

                if fill.allSettled {
                    if !fill.isPressed {
                        button.transform = .identity
                        fill.alpha = 0
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        button.layer.shadowOpacity = 0
                        button.layer.zPosition = 0
                        CATransaction.commit()
                    }
                } else {
                    remaining.append(entry)
                }
            }

            accessorySpringEntries = remaining
            if accessorySpringEntries.isEmpty {
                accessoryDisplayLink?.isPaused = true
            }
        }

        private func pauseAccessorySprings() {
            accessoryDisplayLink?.isPaused = true
            for entry in accessorySpringEntries {
                entry.fill?.releaseTask?.cancel()
                entry.fill?.releaseTask = nil
                entry.fill?.resetToRest()
                entry.fill?.alpha = 0
                if let button = entry.button {
                    button.transform = .identity
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    button.layer.shadowOpacity = 0
                    button.layer.zPosition = 0
                    CATransaction.commit()
                }
            }
            accessorySpringEntries.removeAll()
        }

        private func rebindAccessoryButtons(in root: UIView) {
            if let button = root as? UIButton, let label = button.accessibilityLabel {
                bindAccessoryPressFeedback(to: button)
                if label == Self.functionPageLabel || label == Self.normalPageLabel ||
                    Self.functionKeysByLabel[label] != nil
                {
                    // These are display labels, never literal input. Replace Ghostty's symbol action.
                    var hasCustomAction = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action, event.contains(.touchUpInside) else { return }
                        if action.identifier == Self.accessoryShortcutActionID {
                            hasCustomAction = true
                        } else {
                            existingActions.append(action)
                        }
                    }
                    if !hasCustomAction {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryShortcutActionID) { [weak self, weak button] _ in
                            guard let button else { return }
                            self?.handleAccessoryShortcut(label, button: button)
                        }, for: .touchUpInside)
                    }
                } else if label == TerminalInputAccessoryItem.paste.title {
                    var hasCustomAction = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action, event.contains(.touchUpInside) else { return }
                        if action.identifier == Self.accessoryPasteActionID {
                            hasCustomAction = true
                        } else {
                            existingActions.append(action)
                        }
                    }
                    if !hasCustomAction {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPasteActionID) { [weak self] _ in
                            guard let self else { return }
                            for modifier in [TerminalPublicStickyModifier.ctrl, .alt, .command]
                                where stickyActivation(for: modifier) == .armed
                            {
                                resetStickyModifiers()
                                break
                            }
                            paste(nil)
                        }, for: .touchUpInside)
                    }
                } else if let arrowKey = Self.arrowAccessoryKeys[label] {
                    var hasCustomAction = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action else { return }
                        if action.identifier == Self.accessoryArrowDownActionID {
                            hasCustomAction = true
                        } else if event.contains(.touchUpInside) {
                            existingActions.append(action)
                        }
                    }
                    if !hasCustomAction {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryArrowDownActionID) { [weak self, weak button] _ in
                            guard let self, let button else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowDidRepeat = false
                            accessoryArrowRepeatTask = Task { [weak self, weak button] in
                                try? await Task.sleep(seconds: 0.35)
                                guard !Task.isCancelled,
                                      let self,
                                      let button,
                                      button.isTracking,
                                      button.isTouchInside,
                                      window != nil
                                else { return }
                                accessoryArrowDidRepeat = true
                                let modifiers = currentStickyModifiers()
                                while !Task.isCancelled,
                                      button.isTracking,
                                      button.isTouchInside,
                                      window != nil
                                {
                                    if markedRange != nil {
                                        unmarkText()
                                    }
                                    _ = withSuperInput { _ = sendKey(arrowKey, modifiers: modifiers) }
                                    forgetTypedText()
                                    try? await Task.sleep(seconds: 0.05)
                                }
                            }
                        }, for: .touchDown)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            let shouldSendTap = !accessoryArrowDidRepeat
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                            accessoryArrowDidRepeat = false
                            if shouldSendTap {
                                if markedRange != nil {
                                    unmarkText()
                                }
                                _ = withSuperInput { _ = sendKey(arrowKey) }
                                forgetTypedText()
                            }
                        }, for: .touchUpInside)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                        }, for: .touchDragExit)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                            accessoryArrowDidRepeat = false
                        }, for: [.touchUpOutside, .touchCancel])
                    }
                } else if !Self.modifierAccessoryLabels.contains(label) {
                    var hasWrappedActions = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action, event.contains(.touchUpInside) else { return }
                        if action.identifier == Self.accessoryPreKeyActionID || action.identifier == Self.accessoryPostKeyActionID {
                            hasWrappedActions = true
                        } else {
                            existingActions.append(action)
                        }
                    }
                    if !hasWrappedActions, !existingActions.isEmpty {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPreKeyActionID) { [weak self] _ in
                            guard let self else { return }
                            if markedRange != nil {
                                unmarkText()
                            }
                            isRoutingToSuperInput = true
                        }, for: .touchUpInside)
                        for action in existingActions {
                            button.addAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPostKeyActionID) { [weak self] _ in
                            guard let self else { return }
                            isRoutingToSuperInput = false
                            forgetTypedText()
                        }, for: .touchUpInside)
                    }
                }
            }
            for subview in root.subviews {
                rebindAccessoryButtons(in: subview)
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var remaining = presses
            let onCommandKey = (delegate as? TerminalExtras)?.onCommandKey
            for press in presses {
                guard let key = press.key else { continue }
                let modifiers = key.modifierFlags.intersection([.command, .control, .alternate, .shift])
                guard modifiers == .command || modifiers == [.command, .shift] else { continue }
                let character = key.charactersIgnoringModifiers.lowercased()
                if modifiers == .command, character == "v" || (key.keyCode == .keyboardV && !character.allSatisfy(\.isASCII)) {
                    paste(nil)
                    interceptedPresses.insert(press)
                    remaining.remove(press)
                    continue
                }
                if onCommandKey?(character, modifiers) == true {
                    forgetTypedText()
                    interceptedPresses.insert(press)
                    remaining.remove(press)
                }
            }
            if !remaining.isEmpty {
                let sendsDirectHardwareKey = remaining.contains { press in
                    guard let key = press.key, !Self.modifierKeyCodes.contains(key.keyCode) else { return false }
                    return !shouldDeferHardwareKeyToInputMethod(key)
                }
                if sendsDirectHardwareKey {
                    if markedRange != nil {
                        unmarkText()
                    }
                    forgetTypedText()
                }
                super.pressesBegan(remaining, with: event)
            }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = presses.subtracting(interceptedPresses)
            interceptedPresses.subtract(presses)
            if !remaining.isEmpty {
                let endedDirectHardwareKey = markedRange == nil && remaining.contains { press in
                    guard let key = press.key, !Self.modifierKeyCodes.contains(key.keyCode) else { return false }
                    return !shouldDeferHardwareKeyToInputMethod(key)
                }
                if endedDirectHardwareKey {
                    forgetTypedText()
                }
                super.pressesEnded(remaining, with: event)
            }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = presses.subtracting(interceptedPresses)
            interceptedPresses.subtract(presses)
            if !remaining.isEmpty {
                super.pressesCancelled(remaining, with: event)
            }
        }

        private func shouldDeferHardwareKeyToInputMethod(_ key: UIKey) -> Bool {
            guard key.modifierFlags.isDisjoint(with: [.control, .command]) else { return false }
            if markedRange != nil {
                return true
            }
            guard let language = textInputMode?.primaryLanguage?.lowercased(),
                  language.hasPrefix("zh") || language.hasPrefix("ja") || language.hasPrefix("ko")
            else { return false }
            let characters = key.characters
            guard !characters.isEmpty, !characters.hasPrefix("UIKeyInput") else { return false }
            if characters.count == 1,
               let scalar = characters.unicodeScalars.first,
               scalar.value >= 0xF700, scalar.value <= 0xF8FF
            {
                return false
            }
            return !characters.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }

        override var inputDelegate: (any UITextInputDelegate)? {
            get { isRoutingToSuperInput ? superInputDelegate : systemInputDelegate }
            set { systemInputDelegate = newValue }
        }

        @available(iOS 18.0, *)
        var writingToolsBehavior: UIWritingToolsBehavior {
            get { .none }
            set {}
        }

        override func insertText(_ text: String) {
            if markedRange == nil, text == "\n" || text == "\r" {
                _ = withSuperInput { super.insertText(text) }
                forgetTypedText()
                return
            }
            if hasActiveStickyModifiers {
                if super.markedTextRange != nil {
                    _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
                }
                _ = withSuperInput { super.insertText(text) }
                markedRange = nil
                forgetTypedText()
                return
            }
            if markedRange == nil, selection == NSRange(location: documentLength, length: 0) {
                let sentAsText = withSuperInput { super.insertText(text) }
                guard sentAsText else {
                    forgetTypedText()
                    return
                }
                document += text
                selection = NSRange(location: documentLength, length: 0)
                typedText += text
                return
            }
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            let range = markedRange ?? selection
            document = (document as NSString).replacingCharacters(in: range, with: text)
            markedRange = nil
            selection = NSRange(location: range.location + (text as NSString).length, length: 0)
            syncTypedText()
        }

        override func deleteBackward() {
            if markedRange == nil, hasActiveStickyModifiers {
                _ = withSuperInput { super.deleteBackward() }
                forgetTypedText()
                return
            }
            var deleted = selection
            if deleted.length == 0 {
                guard deleted.location > Self.documentAnchorLength else {
                    if markedRange == nil {
                        if typedText.isEmpty {
                            _ = withSuperInput { super.deleteBackward() }
                        } else {
                            deleteBeforeTypedText()
                        }
                    }
                    return
                }
                deleted = (document as NSString).rangeOfComposedCharacterSequence(at: deleted.location - 1)
            }
            if let marked = markedRange {
                deleted = NSIntersectionRange(deleted, marked)
                guard deleted.length > 0 else { return }
                markedRange = marked.length > deleted.length
                    ? NSRange(location: marked.location, length: marked.length - deleted.length)
                    : nil
            }
            document = (document as NSString).replacingCharacters(in: deleted, with: "")
            selection = NSRange(location: deleted.location, length: 0)
            if let marked = markedRange {
                let markedText = (document as NSString).substring(with: marked)
                let markedSelection = NSRange(
                    location: min(max(selection.location - marked.location, 0), marked.length),
                    length: 0
                )
                _ = withSuperInput { super.setMarkedText(markedText, selectedRange: markedSelection) }
            } else if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
        }

        override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
            let text = markedText ?? ""
            if !text.isEmpty, hasActiveStickyModifiers {
                _ = withSuperInput { super.setMarkedText(text, selectedRange: selectedRange) }
                if super.markedTextRange == nil {
                    markedRange = nil
                    forgetTypedText()
                    return
                }
            }
            let range = markedRange ?? selection
            let length = (text as NSString).length
            document = (document as NSString).replacingCharacters(in: range, with: text)
            markedRange = length > 0 ? NSRange(location: range.location, length: length) : nil
            let clampedLocation = min(max(selectedRange.location, 0), length)
            let clampedLength = min(max(selectedRange.length, 0), length - clampedLocation)
            selection = NSRange(location: range.location + clampedLocation, length: clampedLength)
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
            if length > 0 {
                _ = withSuperInput {
                    super.setMarkedText(text, selectedRange: NSRange(location: clampedLocation, length: clampedLength))
                }
            }
        }

        override func unmarkText() {
            guard markedRange != nil else { return }
            markedRange = nil
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
        }

        override func replace(_ range: UITextRange, withText text: String) {
            guard let rawRange = nsRange(range) else { return }
            if NSMaxRange(rawRange) <= Self.documentAnchorLength {
                if rawRange.length > 0, text.isEmpty {
                    if typedText.isEmpty {
                        _ = withSuperInput { super.deleteBackward() }
                    } else {
                        deleteBeforeTypedText()
                    }
                }
                return
            }
            let editableRange: NSRange
            let replacement: String
            if rawRange.location < Self.documentAnchorLength {
                let start = Self.documentAnchorLength
                let end = max(NSMaxRange(rawRange), start)
                editableRange = NSRange(location: start, length: end - start)
                replacement = text.hasPrefix("\n") ? String(text.dropFirst()) : text
            } else {
                editableRange = rawRange
                replacement = text
            }
            if markedRange == nil,
               selection == NSRange(location: NSMaxRange(editableRange), length: 0),
               (document as NSString).substring(with: editableRange) == " ",
               replacement == "." || replacement == "。"
            {
                return
            }
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            if hasActiveStickyModifiers {
                _ = withSuperInput { super.insertText(replacement) }
                markedRange = nil
                forgetTypedText()
                return
            }
            let length = (replacement as NSString).length
            document = (document as NSString).replacingCharacters(in: editableRange, with: replacement)
            markedRange = nil
            if NSMaxRange(editableRange) <= selection.location {
                selection.location += length - editableRange.length
            } else if editableRange.location < NSMaxRange(selection) {
                selection = NSRange(location: editableRange.location + length, length: 0)
            }
            selection = clampedEditableRange(selection)
            syncTypedText()
        }

        override func text(in range: UITextRange) -> String? {
            nsRange(range).map { (document as NSString).substring(with: $0) }
        }

        override var markedTextRange: UITextRange? {
            markedRange.map(SurfaceTextRange.init)
        }

        override var selectedTextRange: UITextRange? {
            get { SurfaceTextRange(selection) }
            set {
                if let range = newValue.flatMap(nsRange) {
                    selection = clampedEditableRange(range)
                } else {
                    selection = NSRange(location: documentLength, length: 0)
                }
            }
        }

        override var beginningOfDocument: UITextPosition {
            SurfaceTextPosition(0)
        }

        override var endOfDocument: UITextPosition {
            SurfaceTextPosition(documentLength)
        }

        override func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
            guard let from = fromPosition as? SurfaceTextPosition,
                  let to = toPosition as? SurfaceTextPosition
            else { return nil }
            return SurfaceTextRange(
                NSRange(location: min(from.offset, to.offset), length: abs(to.offset - from.offset))
            )
        }

        override func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
            guard let position = position as? SurfaceTextPosition else { return nil }
            let next = position.offset + offset
            return (0 ... documentLength).contains(next) ? SurfaceTextPosition(next) : nil
        }

        override func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
            switch direction {
            case .left, .up: self.position(from: position, offset: -offset)
            default: self.position(from: position, offset: offset)
            }
        }

        override func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
            let delta = offset(from: other, to: position)
            return delta < 0 ? .orderedAscending : delta > 0 ? .orderedDescending : .orderedSame
        }

        override func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
            guard let from = from as? SurfaceTextPosition,
                  let to = toPosition as? SurfaceTextPosition
            else { return 0 }
            return to.offset - from.offset
        }

        override func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
            switch direction {
            case .left, .up: range.start
            default: range.end
            }
        }

        override func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
            switch direction {
            case .left, .up: textRange(from: beginningOfDocument, to: position)
            default: textRange(from: position, to: endOfDocument)
            }
        }

        override func firstRect(for range: UITextRange) -> CGRect {
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard let marked = markedRange,
                  marked.length > 0,
                  let range = nsRange(range)
            else { return baseRect }
            let start = min(max(range.location - marked.location, 0), marked.length)
            let end = min(max(NSMaxRange(range) - marked.location, start), marked.length)
            let width = max(CGFloat(end - start) * baseRect.width, 2)
            return CGRect(
                x: baseRect.minX + CGFloat(start) * baseRect.width,
                y: baseRect.minY,
                width: width,
                height: baseRect.height
            )
        }

        override func caretRect(for position: UITextPosition) -> CGRect {
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard let marked = markedRange,
                  marked.length > 0,
                  let position = position as? SurfaceTextPosition
            else { return baseRect }
            let markedOffset = min(max(position.offset - marked.location, 0), marked.length)
            return CGRect(
                x: baseRect.minX + CGFloat(markedOffset) * baseRect.width,
                y: baseRect.minY,
                width: baseRect.width,
                height: baseRect.height
            )
        }

        override func closestPosition(to point: CGPoint) -> UITextPosition? {
            guard let marked = markedRange, marked.length > 0 else { return endOfDocument }
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard baseRect.width > 0 else { return SurfaceTextPosition(marked.location) }
            let rawIndex = Int(((point.x - baseRect.minX) / baseRect.width).rounded(.down))
            let clamped = min(max(rawIndex, 0), marked.length)
            return SurfaceTextPosition(marked.location + clamped)
        }

        override func closestPosition(to _: CGPoint, within range: UITextRange) -> UITextPosition? {
            range.end
        }

        override func characterRange(at _: CGPoint) -> UITextRange? {
            nil
        }

        @objc(beginFloatingCursorAtPoint:)
        func beginFloatingCursor(at point: CGPoint) {
            floatingCursorAnchor = point
            floatingCursorModifiers = nil
            floatingCursorDidMove = false
        }

        @objc(updateFloatingCursorAtPoint:)
        func updateFloatingCursor(at point: CGPoint) {
            guard markedRange == nil else {
                floatingCursorAnchor = point
                floatingCursorModifiers = nil
                return
            }
            guard var anchor = floatingCursorAnchor else {
                floatingCursorAnchor = point
                return
            }
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            let stepX = max(baseRect.width, 9)
            let stepY = max(baseRect.height, 14)
            let dx = point.x - anchor.x
            let dy = point.y - anchor.y
            let normX = abs(dx) / stepX
            let normY = abs(dy) / stepY
            guard normX >= 1 || normY >= 1 else { return }

            let modifiers = floatingCursorModifiers ?? {
                let captured = currentStickyModifiers()
                floatingCursorModifiers = captured
                return captured
            }()

            if normX >= normY {
                let steps = Int((dx / stepX).rounded(.towardZero))
                guard steps != 0 else { return }
                let key: TerminalKey = steps > 0 ? .arrowRight : .arrowLeft
                for _ in 0 ..< abs(steps) {
                    _ = withSuperInput { _ = sendKey(key, modifiers: modifiers) }
                }
                floatingCursorDidMove = true
                anchor.x += CGFloat(steps) * stepX
                anchor.y = point.y
            } else {
                let steps = Int((dy / stepY).rounded(.towardZero))
                guard steps != 0 else { return }
                let key: TerminalKey = steps > 0 ? .arrowDown : .arrowUp
                for _ in 0 ..< abs(steps) {
                    _ = withSuperInput { _ = sendKey(key, modifiers: modifiers) }
                }
                floatingCursorDidMove = true
                anchor.y += CGFloat(steps) * stepY
                anchor.x = point.x
            }
            floatingCursorAnchor = anchor
        }

        @objc(endFloatingCursor)
        func endFloatingCursor() {
            let didMove = floatingCursorDidMove
            floatingCursorAnchor = nil
            floatingCursorModifiers = nil
            floatingCursorDidMove = false
            if didMove {
                forgetTypedText()
            }
        }

        private func currentStickyModifiers() -> TerminalInputModifiers {
            var modifiers: TerminalInputModifiers = []
            if stickyActivation(for: .ctrl) != .inactive {
                modifiers.insert(.ctrl)
            }
            if stickyActivation(for: .alt) != .inactive {
                modifiers.insert(.alt)
            }
            if stickyActivation(for: .command) != .inactive {
                modifiers.insert(.super_)
            }
            return modifiers
        }

        fileprivate func forgetTypedText() {
            guard !typedText.isEmpty else { return }
            guard markedRange == nil else {
                dropTypedText()
                return
            }
            systemInputDelegate?.selectionWillChange(self)
            systemInputDelegate?.textWillChange(self)
            dropTypedText()
            systemInputDelegate?.textDidChange(self)
            systemInputDelegate?.selectionDidChange(self)
        }

        private func dropTypedText() {
            typedText = ""
            guard let marked = markedRange else {
                document = "\n"
                selection = NSRange(location: Self.documentAnchorLength, length: 0)
                return
            }
            document = "\n" + (document as NSString).substring(with: marked)
            markedRange = NSRange(location: Self.documentAnchorLength, length: marked.length)
            selection = clampedEditableRange(
                NSRange(
                    location: Self.documentAnchorLength + selection.location - marked.location,
                    length: selection.length
                )
            )
        }

        private func deleteBeforeTypedText() {
            let count = typedText.count + 1
            for _ in 0 ..< count {
                _ = sendKey(.backspace)
            }
            if typedText.contains(where: \.isNewline) {
                _ = paste(text: typedText)
            } else if !withSuperInput({ super.insertText(typedText) }) {
                dropTypedText()
            }
        }

        private func syncTypedText() {
            let text = committedDocumentText()
            guard text != typedText else { return }
            let kept = zip(typedText, text).prefix { $0 == $1 }.count
            let deleting = typedText.count - kept
            let inserted = String(text.dropFirst(kept))
            typedText = text
            for _ in 0 ..< deleting {
                _ = sendKey(.backspace)
            }
            guard !inserted.isEmpty else { return }
            if inserted.contains(where: \.isNewline) {
                _ = paste(text: inserted)
            } else if !withSuperInput({ super.insertText(inserted) }) {
                dropTypedText()
            }
        }

        private func committedDocumentText() -> String {
            let withoutMarked = markedRange.map { (document as NSString).replacingCharacters(in: $0, with: "") } ?? document
            return String(withoutMarked.dropFirst())
        }

        @discardableResult
        private func withSuperInput(_ body: () -> Void) -> Bool {
            let previous = isRoutingToSuperInput
            isRoutingToSuperInput = true
            superInputDelegate.didMutateText = false
            body()
            isRoutingToSuperInput = previous
            return superInputDelegate.didMutateText
        }

        private var documentLength: Int {
            (document as NSString).length
        }

        private func clampedDocumentRange(_ range: NSRange) -> NSRange {
            let location = min(max(range.location, 0), documentLength)
            return NSRange(location: location, length: min(max(range.length, 0), documentLength - location))
        }

        private func clampedEditableRange(_ range: NSRange) -> NSRange {
            let location = min(max(range.location, Self.documentAnchorLength), documentLength)
            return NSRange(location: location, length: min(max(range.length, 0), documentLength - location))
        }

        private func nsRange(_ range: UITextRange) -> NSRange? {
            guard let range = range as? SurfaceTextRange else { return nil }
            return clampedDocumentRange(range.range)
        }
    }

    private final class SurfaceDropDelegate: NSObject, UIDropInteractionDelegate {
        weak var surfaceView: SurfaceView?

        init(surfaceView: SurfaceView) {
            self.surfaceView = surfaceView
        }

        func dropInteraction(_: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
            session.items.contains { HostPasteStaging.stageableType(of: $0.itemProvider) != nil }
                || session.canLoadObjects(ofClass: NSURL.self)
                || session.canLoadObjects(ofClass: NSString.self)
        }

        func dropInteraction(_: UIDropInteraction, sessionDidUpdate _: any UIDropSession) -> UIDropProposal {
            UIDropProposal(operation: .copy)
        }

        func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
            guard let surfaceView else { return }
            let sources = session.items.compactMap { HostPasteStaging.Source(provider: $0.itemProvider) }
            if !sources.isEmpty {
                session.progressIndicatorStyle = .none
                surfaceView.receive(sources)
                return
            }

            if session.canLoadObjects(ofClass: NSURL.self) {
                let hasText = session.canLoadObjects(ofClass: NSString.self)
                _ = session.loadObjects(ofClass: NSURL.self) { [weak surfaceView] objects in
                    let urls = objects.compactMap { ($0 as? NSURL).map { $0 as URL } }
                    let fileURLs = urls.filter(\.isFileURL)
                    if !fileURLs.isEmpty {
                        surfaceView?.receive(fileURLs.map(HostPasteStaging.Source.file))
                        return
                    }
                    let deliver: @Sendable (String?) -> Void = { string in
                        Task { @MainActor in
                            guard let surfaceView,
                                  let text = HostPasteStaging.plainText(string: string, urls: urls)
                            else { return }
                            surfaceView.forgetTypedText()
                            _ = surfaceView.pasteWithProtection(text: text)
                        }
                    }
                    guard hasText else {
                        deliver(nil)
                        return
                    }
                    _ = session.loadObjects(ofClass: NSString.self) { strings in
                        let joined = strings.compactMap { ($0 as? NSString).map { $0 as String } }.joined()
                        deliver(joined)
                    }
                }
                return
            }

            if session.canLoadObjects(ofClass: NSString.self) {
                _ = session.loadObjects(ofClass: NSString.self) { [weak surfaceView] objects in
                    let text = objects.compactMap { ($0 as? NSString).map { $0 as String } }.joined()
                    guard !text.isEmpty else { return }
                    Task { @MainActor in
                        guard let surfaceView else { return }
                        surfaceView.forgetTypedText()
                        _ = surfaceView.pasteWithProtection(text: text)
                    }
                }
            }
        }
    }
}

private final nonisolated class SuperInputDelegate: NSObject, UITextInputDelegate, @unchecked Sendable {
    var didMutateText = false

    func selectionWillChange(_: (any UITextInput)?) {}
    func selectionDidChange(_: (any UITextInput)?) {}
    func textWillChange(_: (any UITextInput)?) {
        didMutateText = true
    }

    func textDidChange(_: (any UITextInput)?) {
        didMutateText = true
    }

    @available(iOS 18.4, *)
    func conversationContext(_: UIConversationContext?, didChange _: (any UITextInput)?) {}
}

private final class SurfaceTextPosition: UITextPosition {
    nonisolated let offset: Int

    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }

    override nonisolated func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SurfaceTextPosition else { return false }
        return offset == other.offset
    }

    override nonisolated var hash: Int {
        offset.hashValue
    }
}

private final class SurfaceTextRange: UITextRange {
    nonisolated let range: NSRange

    init(_ range: NSRange) {
        self.range = range
        super.init()
    }

    override var start: UITextPosition {
        SurfaceTextPosition(range.location)
    }

    override var end: UITextPosition {
        SurfaceTextPosition(NSMaxRange(range))
    }

    override var isEmpty: Bool {
        range.length == 0
    }

    override nonisolated func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SurfaceTextRange else { return false }
        return range == other.range
    }

    override nonisolated var hash: Int {
        var hasher = Hasher()
        hasher.combine(range.location)
        hasher.combine(range.length)
        return hasher.finalize()
    }
}

private final class SoftwareKeyboardTracker {
    static let shared = SoftwareKeyboardTracker()
    private(set) var isOnScreen = false

    private init() {
        let center = NotificationCenter.default
        for name in [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
        ] {
            center.addObserver(self, selector: #selector(keyboardFrameDidChange(_:)), name: name, object: nil)
        }
    }

    @objc private func keyboardFrameDidChange(_ notification: Notification) {
        if notification.name == UIResponder.keyboardWillHideNotification
            || notification.name == UIResponder.keyboardDidHideNotification,
           GCKeyboard.coalesced == nil
        {
            isOnScreen = false
            return
        }
        guard let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            isOnScreen = false
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let screenBounds = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen.bounds else {
            isOnScreen = false
            return
        }
        isOnScreen = frame.height > 0 && frame.intersects(screenBounds)
    }
}
