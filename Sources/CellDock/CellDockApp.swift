import AppKit
import Darwin
import SwiftUI

@main
struct CellDockApp: App {
    @NSApplicationDelegateAdaptor(AppTerminationDelegate.self) private var appDelegate
    // Holding @StateObject on App forces SwiftUI to re-evaluate App.body and
    // .commands on every AppState objectWillChange, which triggers WindowServer
    // SetMenuBars IPCs while the app is backgrounded. A plain container keeps
    // observation inside the windows that actually render AppState.
    private let runtime = AppRuntimeContainer()

    init() {
        ModuleMaintenanceCLI.runIfRequested()
        AppIdentityMigration.migratePreferencesIfNeeded()
        runtime.appState.start()
        appDelegate.configure(appState: runtime.appState)
        SettingsSceneWindowRegistry.shared.onReopenSettings = { [weak appState = runtime.appState] in
            appState?.showPhoneWindow(section: .settings)
        }
    }

    var body: some Scene {
        Settings {
            Color.clear
                .frame(width: 1, height: 1)
                .onAppear {
                    runtime.appState.showPhoneWindow(section: .settings)
                    DispatchQueue.main.async {
                        SettingsSceneWindowRegistry.shared.orderOut()
                    }
                }
                .background(SettingsSceneWindowReader())
                .cellDockLanguageEnvironment()
        }
        .commands {
            CellDockCommands(appState: runtime.appState)
        }
    }
}

@MainActor
private final class AppRuntimeContainer {
    let appState = AppState()
}

@MainActor
enum AppActivationPolicyCoordinator {
    static func activateRegularWindow(_ window: NSWindow?) {
        setRegularIfNeeded()
        window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    static func setRegularIfNeeded() {
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
    }

    static func revertToAccessoryIfNoVisibleWindows() {
        guard !MainWindowController.shared.isVisible,
              !StandaloneFlowWindowController.shared.hasVisibleWindows,
              !CommunicationWindowController.shared.hasVisibleWindows,
              !InitialSetupWindowController.shared.isVisible else {
            return
        }
        if NSApplication.shared.activationPolicy() != .accessory {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }
}

private enum ModuleMaintenanceCLI {
    static func runIfRequested() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let action = arguments.first,
              action == "--module-shell" || action == "--module-push" else {
            return
        }

        func fail(_ message: String, code: Int32 = 64) -> Never {
            FileHandle.standardError.write(Data("CellDock module tool: \(message)\n".utf8))
            Darwin.exit(code)
        }

        guard arguments.count >= 3 else {
            fail("usage: --module-shell LOCATION COMMAND | --module-push LOCATION LOCAL_PATH REMOTE_PATH")
        }
        let rawLocation = arguments[1].lowercased().hasPrefix("0x")
            ? String(arguments[1].dropFirst(2))
            : arguments[1]
        guard let locationID = UInt32(rawLocation, radix: 16), locationID != 0 else {
            fail("LOCATION must be a non-zero hexadecimal USB location ID")
        }

        let controller = ADBModuleController(locationID: locationID)
        do {
            switch action {
            case "--module-shell":
                let command = arguments.dropFirst(2).joined(separator: " ")
                guard !command.isEmpty else { fail("COMMAND cannot be empty") }
                let result = try controller.shellChecked(command, timeout: 30)
                FileHandle.standardOutput.write(Data(result.output.utf8))
                Darwin.exit(Int32(clamping: result.status))
            case "--module-push":
                guard arguments.count == 4 else {
                    fail("usage: --module-push LOCATION LOCAL_PATH REMOTE_PATH")
                }
                let localURL = URL(fileURLWithPath: arguments[2])
                let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
                try controller.push(data, to: arguments[3])
                print("pushed \(data.count) bytes to \(arguments[3])")
                Darwin.exit(0)
            default:
                fail("unsupported action")
            }
        } catch {
            fail(error.localizedDescription, code: 1)
        }
    }
}

private struct CellDockCommands: Commands {
    @ObservedObject private var languageController = AppLanguageController.shared
    @ObservedObject private var updaterManager = UpdaterManager.shared
    let appState: AppState

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(L10n.tr("检查更新…")) {
                updaterManager.checkForUpdates()
            }
            .disabled(!updaterManager.canCheckForUpdates)
        }

        CommandGroup(replacing: .appSettings) {
            Button(L10n.tr("设置…")) {
                appState.showStandaloneSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

@MainActor
final class SettingsSceneWindowRegistry: NSObject, NSWindowDelegate {
    static let shared = SettingsSceneWindowRegistry()

    private weak var window: NSWindow?
    var onReopenSettings: (() -> Void)?

    private override init() {
        super.init()
    }

    func register(_ window: NSWindow?) {
        self.window = window
        window?.delegate = self
    }

    func orderOut() {
        window?.orderOut(nil)
        // Release the SwiftUI hosting view so the hidden placeholder Settings window runs zero
        // layout or constraint passes in the background.
        window?.contentViewController = nil
        window?.contentView = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onReopenSettings?()
        DispatchQueue.main.async {
            self.orderOut()
        }
    }
}

private struct SettingsSceneWindowReader: NSViewRepresentable {
    func makeNSView(context: Context) -> SettingsSceneWindowReaderView {
        SettingsSceneWindowReaderView()
    }

    func updateNSView(_ nsView: SettingsSceneWindowReaderView, context: Context) {
        nsView.registerWindow()
    }
}

private final class SettingsSceneWindowReaderView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerWindow()
    }

    func registerWindow() {
        SettingsSceneWindowRegistry.shared.register(window)
    }
}
