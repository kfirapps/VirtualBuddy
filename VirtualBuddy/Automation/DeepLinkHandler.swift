import SwiftUI
import VirtualCore
import VirtualUI
import OSLog
import DeepLinkSecurity

typealias WindowUpdatingClosure = (_ perform: () -> Void) -> Void

extension Notification.Name {
    /// Notification sent from ``DeepLinkHandler`` when it wants the SwiftUI app to open the library window.
    static let openVirtualBuddyLibraryWindow = Notification.Name("codes.rambo.VirtualBuddy.OpenLibraryWindow")
}

final class DeepLinkHandler {

    private let settingsContainer: VBSettingsContainer
    private let updateController: SoftwareUpdateController
    private let library: VMLibraryController
    private let sessionManager: VirtualMachineSessionUIManager

    let runner: ActionRunner

    static var shared: DeepLinkHandler {
        guard let _shared else {
            fatalError("Attempting to access DeepLinkHandler instance before calling bootstrap()")
        }
        return _shared
    }

    private static var _shared: DeepLinkHandler!

    @MainActor
    static func bootstrap(library: VMLibraryController) {
        DeepLinkHandler._shared = DeepLinkHandler(library: library)
        DeepLinkHandler.shared.install()
    }

    @MainActor
    private init(library: VMLibraryController) {
        self.settingsContainer = VBSettingsContainer.current
        self.updateController = SoftwareUpdateController.shared
        self.library = library
        self.sessionManager = VirtualMachineSessionUIManager.shared
        self.runner = ActionRunner(
            settingsContainer: settingsContainer,
            updateController: updateController,
            library: library,
            sessionManager: sessionManager
        )
    }

    private lazy var logger = Logger(subsystem: kShellAppSubsystem, category: String(describing: Self.self))

    private let namespace = "VirtualBuddy"
    private let keyID = "c3bfea24ee1ca95700a4e56d73097aac"

    private(set) lazy var sentinel = DeepLinkSentinel(
        authUI: DeepLinkAuthUIPresenter(),
        authStore: KeychainDeepLinkAuthStore(namespace: namespace, keyID: keyID),
        managementStore: UserDefaultsDeepLinkManagementStore(),
        responseHandler: { [weak self] url in
            guard let self else {
                throw Failure("Deep-link handler is unavailable.")
            }

            let action = try DeepLinkAction(url)
            return try await self.runner.runWithResponse(action)
        }
    )

    func actions() -> AsyncCompactMapSequence<AsyncStream<URL>, DeepLinkAction> {
        sentinel.openURL.compactMap { url in
            do {
                let action = try DeepLinkAction(url)

                self.logger.debug("Action: \(String(describing: action))")

                return action
            } catch {
                self.logger.error("Error processing deep link URL \"\(url)\": \(error, privacy: .public)")
                return nil
            }
        }
    }

    func install() {
        sentinel.installAppleEventHandler()

        Task {
            for await action in DeepLinkHandler.shared.actions() {
                await runner.run(action)
            }
        }
    }

    @MainActor
    final class ActionRunner {
        private lazy var logger = Logger(subsystem: kShellAppSubsystem, category: String(describing: Self.self))

        private let settingsContainer: VBSettingsContainer
        private let updateController: SoftwareUpdateController
        private let library: VMLibraryController
        private let sessionManager: VirtualMachineSessionUIManager
        private let openWindow = OpenCocoaWindowAction.default

        init(settingsContainer: VBSettingsContainer,
             updateController: SoftwareUpdateController,
             library: VMLibraryController,
             sessionManager: VirtualMachineSessionUIManager)
        {
            self.settingsContainer = settingsContainer
            self.updateController = updateController
            self.library = library
            self.sessionManager = sessionManager
        }

        func run(_ action: DeepLinkAction) async {
            do {
                _ = try await runWithResponse(action)
            } catch {
                logger.error("Deep link action failed: \(error, privacy: .public)")
            }
        }

        func runWithResponse(_ action: DeepLinkAction) async throws -> String {
            switch action {
                case .library:
                    NotificationCenter.default.post(name: .openVirtualBuddyLibraryWindow, object: action)
                case .authorize:
                    break
                case .list:
                    return try virtualMachineListJSON()
                case .open(let params):
                    try openVM(named: params.name, options: nil)
                case .boot(let params):
                    var effectiveOptions = params.options ?? VMSessionOptions.default
                    effectiveOptions.autoBoot = true
                    effectiveOptions.allowsUserInteraction = false
                    try await bootVM(named: params.name, options: effectiveOptions)
                case .stop(let params):
                    try await stopVM(named: params.name)
                case .forceStop(let params):
                    try await forceStopVM(named: params.name)
                case .reconnectNetwork(let params):
                    try reconnectNetwork(forVMNamed: params.name)
                case .restart(let params):
                    guard params.force else {
                        throw Failure("Automated restart requires explicit force authorization.")
                    }
                    try await forceRestartVM(named: params.name)
                }

            return ""
        }

        private func virtualMachineListJSON() throws -> String {
            let names = library.virtualMachines
                .map(\.name)
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            let data = try JSONEncoder().encode(names)

            guard let json = String(data: data, encoding: .utf8) else {
                throw Failure("Failed to encode the virtual machine list.")
            }

            return json
        }

        func openVM(named name: String, options: VMSessionOptions?) throws {
            let vm = try getVM(named: name)

            sessionManager.launch(vm, library: library, options: options)
        }

        func bootVM(named name: String, options: VMSessionOptions) async throws {
            let vm = try getVM(named: name)

            guard let controller = library.activeController(for: vm.id) else {
                sessionManager.launch(vm, library: library, options: options)
                return
            }

            switch controller.state {
            case .idle, .stopped:
                controller.options = options
                try await controller.start()
            default:
                throw Failure("Can't boot virtual machine \(name.wrappedInSmartQuotes) because it's already active.")
            }
        }

        func stopVM(named name: String) async throws {
            let controller = try getController(forVMNamed: name)

            switch controller.state {
            case .idle, .stopped:
                throw Failure("Can't stop virtual machine \(name.wrappedInSmartQuotes) because it's not running.")
            default:
                try await controller.stop()
            }
        }

        func forceStopVM(named name: String) async throws {
            let controller = try getController(forVMNamed: name)

            switch controller.state {
            case .idle, .stopped:
                throw Failure("Can't force-stop virtual machine \(name.wrappedInSmartQuotes) because it's not running.")
            default:
                try await controller.forceStop()
            }
        }

        func reconnectNetwork(forVMNamed name: String) throws {
            let controller = try getController(forVMNamed: name)
            try controller.reconnectNetwork()
        }

        func forceRestartVM(named name: String) async throws {
            let vm = try getVM(named: name)

            if let controller = library.activeController(for: vm.id) {
                switch controller.state {
                case .idle, .stopped:
                    break
                default:
                    try await controller.forceStop()
                }

                var options = VMSessionOptions.default
                options.allowsUserInteraction = false
                controller.options = options
                try await controller.start()
                return
            }

            var options = VMSessionOptions.default
            options.autoBoot = true
            options.allowsUserInteraction = false
            sessionManager.launch(vm, library: library, options: options)
        }

        func getVM(named name: String) throws -> VBVirtualMachine {
            guard let vm = library.virtualMachine(named: name) else {
                throw Failure("Couldn't find a virtual machine with the name \(name.wrappedInSmartQuotes).")
            }
            return vm
        }

        func getController(forVMNamed name: String) throws -> VMController {
            let vm = try getVM(named: name)
            guard let controller = library.activeController(for: vm.id) else {
                throw Failure("Couldn't find active instance of virtual machine with the name \(name.wrappedInSmartQuotes).")
            }
            return controller
        }
    }
}

private final class DeepLinkAuthUIPresenter: DeepLinkAuthUI {
    func presentDeepLinkAuth(for request: OpenDeepLinkRequest) async throws -> DeepLinkClientAuthorization {
        try await DeepLinkAuthPanel.run(for: request)
    }
}

extension String {
    var wrappedInSmartQuotes: String { "“\(self)”" }
}
