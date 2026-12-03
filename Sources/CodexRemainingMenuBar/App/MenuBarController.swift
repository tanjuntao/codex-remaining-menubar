import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarController: NSObject {
    private static let panelSize = NSSize(width: 340, height: 820)
    private static let panelSpacing: CGFloat = 6

    private let statusItem: NSStatusItem
    private let panel: MenuBarPanel
    private let viewModel: UsageViewModel
    private var cancellables: Set<AnyCancellable> = []
    private var outsideClickMonitor: Any?
    private var keyboardMonitor: Any?

    init(viewModel: UsageViewModel) {
        self.viewModel = viewModel
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        panel = MenuBarPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp])
        }

        configurePanel()

        let codex = viewModel.$snapshot.map { $0?.mostConstrainedRemainingPercent }
            .combineLatest(viewModel.$isRefreshing, viewModel.$errorMessage, viewModel.$hasFreshQuotaData)
        let gemini = viewModel.$geminiSnapshot.map { $0?.mostConstrainedRemainingPercent }
            .combineLatest(viewModel.$isRefreshingGemini, viewModel.$geminiErrorMessage, viewModel.$hasFreshGeminiQuotaData)

        viewModel.$selectedProvider
            .combineLatest(viewModel.$menuBarDisplayMode, codex, gemini)
            .sink { [weak self] provider, displayMode, codex, gemini in
                let (remainingPercent, isRefreshing, errorMessage, hasFreshQuotaData) = provider == .codex ? codex : gemini
                self?.updateStatusItem(
                    provider: provider,
                    presentation: .make(
                        provider: provider,
                        remainingPercent: remainingPercent,
                        isRefreshing: isRefreshing,
                        errorMessage: errorMessage,
                        displayMode: displayMode,
                        hasFreshQuotaData: hasFreshQuotaData
                    )
                )
            }
            .store(in: &cancellables)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if panel.isVisible {
            closePanel()
        } else {
            showPanel(relativeTo: button)
            Task { await viewModel.refresh() }
        }
    }

    private func configurePanel() {
        panel.acceptsMouseMovedEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]

        let backgroundView = NSVisualEffectView()
        backgroundView.material = .popover
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = 14
        backgroundView.layer?.masksToBounds = true

        let hostingView = NSHostingView(rootView: UsagePopoverView(viewModel: viewModel))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        backgroundView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: backgroundView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: backgroundView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: backgroundView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: backgroundView.bottomAnchor)
        ])
        panel.contentView = backgroundView
    }

    private func installDismissalMonitors() {
        guard outsideClickMonitor == nil, keyboardMonitor == nil else { return }

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePanel()
            }
        }

        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, self.panel.isVisible else {
                return event
            }
            return self.handleKeyboardShortcut(event) ? nil : event
        }
    }

    private func handleKeyboardShortcut(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            closePanel()
            return true
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.contains(.command),
              modifiers.intersection([.control, .option, .shift]).isEmpty,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }

        switch key {
        case "q":
            NSApplication.shared.terminate(nil)
        case "w":
            closePanel()
        case "r":
            Task { await viewModel.refresh() }
        case "u":
            if let url = viewModel.selectedProvider.fullUsageURL {
                NSWorkspace.shared.open(url)
            }
        default:
            return false
        }
        return true
    }

    private func showPanel(relativeTo button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }

        let buttonRectInWindow = button.convert(button.bounds, to: nil)
        let buttonRectOnScreen = buttonWindow.convertToScreen(buttonRectInWindow)
        let visibleFrame = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        var panelSize = Self.panelSize
        if let visibleFrame {
            panelSize.height = min(panelSize.height, max(1, min(buttonRectOnScreen.minY, visibleFrame.maxY) - visibleFrame.minY - Self.panelSpacing))
        }

        let origin = MenuBarPanelPositioner.origin(
            anchorRect: buttonRectOnScreen,
            panelSize: panelSize,
            visibleFrame: visibleFrame,
            verticalSpacing: Self.panelSpacing
        )
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: false)
        panel.makeKeyAndOrderFront(nil)
        installDismissalMonitors()
    }

    private func closePanel() {
        panel.orderOut(nil)

        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let keyboardMonitor {
            NSEvent.removeMonitor(keyboardMonitor)
            self.keyboardMonitor = nil
        }
    }

    private func updateStatusItem(provider: UsageProvider, presentation: MenuBarStatusPresentation) {
        guard let button = statusItem.button else { return }
        button.setAccessibilityLabel(provider.panelTitle)

        if let iconName = presentation.iconName {
            button.image = NSImage(
                systemSymbolName: iconName,
                accessibilityDescription: provider.panelTitle
            )
            button.imagePosition = .imageLeading
        } else {
            button.image = nil
        }

        button.title = presentation.title
        button.toolTip = presentation.toolTip
    }
}

struct MenuBarStatusPresentation: Equatable {
    let iconName: String?
    let title: String
    let toolTip: String

    static func make(
        snapshot: UsageSnapshot?,
        isRefreshing: Bool,
        errorMessage: String?,
        displayMode: MenuBarDisplayMode,
        hasFreshQuotaData: Bool
    ) -> Self {
        make(
            provider: .codex,
            remainingPercent: snapshot?.mostConstrainedRemainingPercent,
            isRefreshing: isRefreshing,
            errorMessage: errorMessage,
            displayMode: displayMode,
            hasFreshQuotaData: hasFreshQuotaData
        )
    }

    static func make(
        provider: UsageProvider,
        remainingPercent: Int?,
        isRefreshing: Bool,
        errorMessage: String?,
        displayMode: MenuBarDisplayMode,
        hasFreshQuotaData: Bool
    ) -> Self {
        let iconName: String?
        if displayMode == .percentageOnly {
            iconName = nil
        } else if errorMessage != nil {
            iconName = "exclamationmark.triangle"
        } else if !hasFreshQuotaData, isRefreshing {
            iconName = "arrow.triangle.2.circlepath"
        } else {
            iconName = provider.menuBarIconName
        }

        if let errorMessage {
            return Self(
                iconName: iconName,
                title: displayMode == .iconOnly ? "" : " !",
                toolTip: errorMessage
            )
        } else if hasFreshQuotaData, let remaining = remainingPercent {
            return Self(
                iconName: iconName,
                title: displayMode == .iconOnly ? "" : " \(remaining)%",
                toolTip: "\(provider.displayName) 剩余额度 \(remaining)%"
            )
        } else if isRefreshing {
            return Self(
                iconName: iconName,
                title: displayMode == .iconOnly ? "" : " …",
                toolTip: "正在读取 \(provider.panelTitle)"
            )
        } else {
            return Self(
                iconName: iconName,
                title: displayMode == .iconOnly ? "" : " —",
                toolTip: provider.panelTitle
            )
        }
    }
}

final class MenuBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum MenuBarPanelPositioner {
    static func origin(
        anchorRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect?,
        verticalSpacing: CGFloat = 0
    ) -> CGPoint {
        var x = anchorRect.midX - panelSize.width / 2
        var panelTop = anchorRect.minY

        if let visibleFrame {
            let maximumX = max(visibleFrame.minX, visibleFrame.maxX - panelSize.width)
            x = min(max(x, visibleFrame.minX), maximumX)
            panelTop = min(panelTop, visibleFrame.maxY)
        }

        var y = panelTop - max(0, verticalSpacing) - panelSize.height
        if let visibleFrame {
            y = max(y, visibleFrame.minY)
        }

        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}
