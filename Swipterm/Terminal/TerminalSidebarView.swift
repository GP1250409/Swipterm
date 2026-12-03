import GhosttyTerminal
import Perception
import SwiftUI
import UIKit

@Perceptible
final class SidebarCornerMetrics {
    var windowLeadingRadius: CGFloat = 0
}

struct TerminalSidebarView: View {
    private static let buttonSize: CGFloat = 44
    private static let edgeMargin: CGFloat = 16

    let sessionManager: TerminalSessionManager
    let cornerMetrics: SidebarCornerMetrics
    let showsHideButton: () -> Bool
    let onHideSidebar: () -> Void
    let onSelectSession: () -> Void
    let onOpenSettings: () -> Void
    let onManageShortcuts: () -> Void

    @State private var leadingCornerRadius: CGFloat?
    @State private var trailingCornerRadius: CGFloat = 0
    @State private var showsNetwork = false

    var body: some View {
        WithPerceptionTracking {
            let theme = sessionManager.activeSession?.extras.backgroundColor
            let content = sessionList
                .overlay {
                    bottomButtons
                }
                .background {
                    (theme.map(Color.init) ?? Color(uiColor: .secondarySystemBackground))
                        .ignoresSafeArea()
                }
                .modifier(ThemeColorSchemeModifier(colorScheme: theme?.colorScheme))
                .navigationBarTitleDisplayMode(.inline)
            if #available(iOS 26.0, *) {
                content
                    .navigationTitle(Text(verbatim: "Swipterm"))
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            newSessionMenu
                        }
                    }
            } else {
                let showsHide = showsHideButton()
                content
                    .navigationTitle(showsHide ? Text(verbatim: "") : Text(verbatim: "Swipterm"))
                    .toolbar {
                        ToolbarItemGroup(placement: .navigationBarLeading) {
                            if showsHide {
                                sidebarTitle
                            }
                        }
                        ToolbarItem(placement: .navigationBarTrailing) {
                            // One item so the gap matches the bottom buttons instead of the bar's item spacing.
                            HStack(spacing: 12) {
                                newSessionMenu
                                if showsHide {
                                    Button(action: onHideSidebar) {
                                        ToolbarSymbolLabel(title: "Close", symbol: "sidebar.leading")
                                    }
                                    .toolbarSymbolTint()
                                }
                            }
                            .modifier(PlainToolbarControlsModifier())
                        }
                    }
            }
        }
    }

    private var sidebarTitle: some View {
        Text(verbatim: "Swipterm")
            .font(.headline)
            .foregroundStyle(.primary)
    }

    private var newSessionMenu: some View {
        Menu {
            Section {
                NewSessionMenuItems(sessionManager: sessionManager, onAdd: onSelectSession)
            }
            Section {
                Button(action: onManageShortcuts) {
                    Label("Manage Shortcuts", systemImage: "slider.horizontal.3")
                }
            }
        } label: {
            ToolbarSymbolLabel(title: "New Session", symbol: "plus")
        }
        .toolbarSymbolTint()
    }

    @ViewBuilder
    private var sessionList: some View {
        let list = ScrollView {
            ReorderableSessionStack(sessionManager: sessionManager, axis: .vertical, spacing: 4) { session in
                WithPerceptionTracking {
                    TerminalSidebarRow(
                        session: session,
                        isSelected: session.id == sessionManager.activeSessionID,
                        onSelect: {
                            sessionManager.activeSessionID = session.id
                            onSelectSession()
                        },
                        onClose: {
                            sessionManager.closeSession(id: session.id)
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        if #available(iOS 17, *) {
            list.contentMargins(.bottom, Self.buttonSize + Self.edgeMargin, for: .scrollContent)
        } else {
            list.safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: Self.buttonSize + Self.edgeMargin)
            }
        }
    }

    @ViewBuilder
    private var bottomButtons: some View {
        let network = sessionManager.services.system.network
        let buttons = HStack(spacing: 12) {
            SidebarButton(symbol: "power", label: "Shut Down", size: Self.buttonSize, action: sessionManager.services.system.shutDown)
            SidebarButton(symbol: "network", label: "Network", size: Self.buttonSize, showsBadge: network.hasNewPorts) {
                showsNetwork = true
            }
            .popover(isPresented: $showsNetwork) {
                NetworkPanel(monitor: network)
            }
            SidebarButton(symbol: "gearshape", label: "Settings", size: Self.buttonSize, action: onOpenSettings)
        }
        if #available(iOS 26.0, *) {
            let leadingInset = Self.cornerInset(radius: leadingCornerRadius ?? cornerMetrics.windowLeadingRadius)
            let trailingInset = Self.cornerInset(radius: trailingCornerRadius)
            buttons
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.bottom, max(leadingInset, trailingInset))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .background {
                    SidebarCornerReader { leading, trailing in
                        leadingCornerRadius = leading
                        trailingCornerRadius = trailing
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .onChange(of: cornerMetrics.windowLeadingRadius) { _, _ in
                    leadingCornerRadius = nil
                }
        } else {
            buttons
                .padding(.horizontal, Self.edgeMargin)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
    }

    private static func cornerInset(radius: CGFloat) -> CGFloat {
        let buttonRadius = buttonSize / 2
        let excess = max(0, radius - buttonRadius - edgeMargin)
        return edgeMargin + excess * (1 - 0.5.squareRoot())
    }
}

struct NewSessionMenuItems: View {
    let sessionManager: TerminalSessionManager
    let onAdd: () -> Void

    var body: some View {
        WithPerceptionTracking {
            Button {
                sessionManager.addSession()
                onAdd()
            } label: {
                Label("New Terminal", systemImage: "plus")
            }
            ForEach(sessionManager.services.settings.shortcuts) { shortcut in
                Button {
                    sessionManager.addSession(shortcut: shortcut)
                    onAdd()
                } label: {
                    Label {
                        Text(verbatim: shortcut.name)
                    } icon: {
                        Image(systemName: shortcut.symbolName)
                    }
                }
            }
        }
    }
}

/// Toolbar button chrome pads each control; drop it so controls grouped in one item are spaced only by their stack.
private struct PlainToolbarControlsModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .menuStyle(.button)
                .buttonStyle(.plain)
        } else {
            content.buttonStyle(.plain)
        }
    }
}

private struct ThemeColorSchemeModifier: ViewModifier {
    let colorScheme: ColorScheme?

    func body(content: Content) -> some View {
        if let colorScheme {
            if #available(iOS 16.0, *) {
                content
                    .environment(\.colorScheme, colorScheme)
                    .toolbarColorScheme(colorScheme, for: .navigationBar)
            } else {
                content.environment(\.colorScheme, colorScheme)
            }
        } else {
            content
        }
    }
}

private struct SidebarButton: View {
    let symbol: String
    let label: LocalizedStringKey
    let size: CGFloat
    var showsBadge = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let icon = Image(systemName: symbol)
                .font(.body.weight(.medium))
                .imageScale(.large)
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
            if #available(iOS 26.0, *) {
                icon
                    .glassEffect(.regular.interactive(), in: Circle())
                    .contentShape(Circle())
            } else {
                icon
                    .background(.regularMaterial, in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if showsBadge {
                Circle()
                    .fill(.yellow)
                    .frame(width: 12, height: 12)
                    .offset(x: -2, y: 2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(showsBadge ? Text("New Ports") : Text(verbatim: ""))
    }
}

@available(iOS 26.0, *)
private struct SidebarCornerReader: UIViewRepresentable {
    let onChange: (CGFloat, CGFloat) -> Void

    func makeUIView(context _: Context) -> View {
        View(onChange: onChange)
    }

    func updateUIView(_ view: View, context _: Context) {
        view.onChange = onChange
    }

    final class View: UIView {
        var onChange: (CGFloat, CGFloat) -> Void
        private var lastLeading: CGFloat = -1
        private var lastTrailing: CGFloat = -1

        init(onChange: @escaping (CGFloat, CGFloat) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            cornerConfiguration = .corners(radius: .containerConcentric())
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !bounds.isEmpty, let window else { return }
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let frameInWindow = convert(bounds, to: window)
            let isOffscreen = isRTL
                ? frameInWindow.maxX > window.bounds.maxX + 1
                : frameInWindow.minX < window.bounds.minX - 1
            guard !isOffscreen else { return }
            let leading = effectiveRadius(corner: isRTL ? .bottomRight : .bottomLeft)
            let trailing = effectiveRadius(corner: isRTL ? .bottomLeft : .bottomRight)
            guard leading != lastLeading || trailing != lastTrailing else { return }
            lastLeading = leading
            lastTrailing = trailing
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                onChange(lastLeading, lastTrailing)
            }
        }
    }
}

private struct TerminalSidebarRow: View {
    let session: TerminalSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: 4) {
                Button(action: onSelect) {
                    Text(session.title)
                        .font(.body.weight(isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityLabel(Text("Close Session"))
            }
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.11))
                }
            }
            .drawingGroup()
            .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
