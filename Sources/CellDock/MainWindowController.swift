import AppKit
import SwiftUI

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    private var window: NSWindow?
    private weak var appState: AppState?
    private var closesAfterPresentedFlow = false
    private var closeRequestSerial = 0

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appLanguageDidChange),
            name: .cellDockAppLanguageDidChange,
            object: nil
        )
    }

    @objc private func appLanguageDidChange() {
        window?.title = L10n.tr("设备与网络")
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    var isUnoccluded: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return window.occlusionState.contains(.visible)
    }

    func configure(appState: AppState) {
        self.appState = appState
    }

    func show() {
        cancelPendingClose()
        closesAfterPresentedFlow = false
        showWindow()
    }

    func showForPresentedFlow() {
        let wasAlreadyVisible = window?.isVisible == true
        cancelPendingClose()
        closesAfterPresentedFlow = !wasAlreadyVisible
        showWindow()
    }

    func presentedFlowDidDismiss() {
        guard closesAfterPresentedFlow, let window else { return }
        closesAfterPresentedFlow = false
        closeRequestSerial &+= 1
        closeWhenSheetDetaches(window, requestSerial: closeRequestSerial, attemptsRemaining: 40)
    }

    private func cancelPendingClose() {
        closeRequestSerial &+= 1
    }

    private func closeWhenSheetDetaches(
        _ targetWindow: NSWindow,
        requestSerial: Int,
        attemptsRemaining: Int
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak targetWindow] in
            guard let self,
                  let targetWindow,
                  self.closeRequestSerial == requestSerial,
                  self.window === targetWindow,
                  targetWindow.isVisible else {
                return
            }
            if targetWindow.attachedSheet != nil, attemptsRemaining > 0 {
                self.closeWhenSheetDetaches(
                    targetWindow,
                    requestSerial: requestSerial,
                    attemptsRemaining: attemptsRemaining - 1
                )
                return
            }
            guard targetWindow.attachedSheet == nil else { return }
            targetWindow.performClose(nil)
        }
    }

    private func makeHostingController(appState: AppState) -> NSHostingController<AnyView> {
        let rootView = AnyView(
            MenuContentView(presentation: .window)
                .environmentObject(appState)
                .cellDockLanguageEnvironment()
        )
        return NSHostingController(rootView: rootView)
    }

    private func showWindow() {
        guard let appState else { return }
        if window == nil {
            let hostingController = makeHostingController(appState: appState)
            let window = NSWindow(contentViewController: hostingController)
            window.title = L10n.tr("设备与网络")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .visible
            // Only the title bar should move the window. Dragging controls,
            // message text, or empty content must remain a content gesture.
            window.isMovableByWindowBackground = false
            window.minSize = NSSize(width: 520, height: 500)
            window.setContentSize(NSSize(width: 560, height: 620))
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("CellDockMainWindow.v2")
            window.delegate = self
            window.center()
            self.window = window
        } else if let existing = window, existing.contentViewController == nil {
            // The hosting controller was detached when the window closed;
            // reattach it while preserving the user's saved size and position.
            let savedFrame = existing.frame
            existing.contentViewController = makeHostingController(appState: appState)
            existing.setFrame(savedFrame, display: false)
        }

        AppActivationPolicyCoordinator.activateRegularWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        // The status item and its panel own the application lifetime. Closing
        // this standard window only orders it out; modem/SMS monitoring continues.
        appState?.dismissTransientMessage()
        cancelPendingClose()
        closesAfterPresentedFlow = false
        // Detach the SwiftUI hierarchy so the closed window runs 0 layout
        // passes in the background. showWindow() reattaches it on reopen.
        window?.contentViewController = nil
        window?.contentView = nil
        // The window is still visible during windowWillClose, so defer the
        // accessory fallback until close finishes.
        DispatchQueue.main.async {
            AppActivationPolicyCoordinator.revertToAccessoryIfNoVisibleWindows()
        }
    }
}
