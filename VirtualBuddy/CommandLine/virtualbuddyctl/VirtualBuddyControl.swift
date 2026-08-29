import AppKit
import ArgumentParser
import DeepLinkSecurity
import Foundation

struct VirtualBuddyControl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "virtualbuddyctl",
        abstract: "Controls VirtualBuddy virtual machines through authenticated automation.",
        subcommands: [
            Authorize.self,
            List.self,
            Boot.self,
            Stop.self,
            ForceStop.self,
            ReconnectNetwork.self,
            Restart.self,
        ]
    )
}

private extension VirtualBuddyControl {
    struct Authorize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Requests authorization for VirtualBuddy automation."
        )

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(
                action: "authorize",
                expectsResponse: true,
                dryRun: dryRun
            )
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Lists virtual machines as a JSON array of names."
        )

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            if let response = try VirtualBuddyAutomationDispatcher.dispatch(
                action: "list",
                expectsResponse: true,
                dryRun: dryRun
            ) {
                print(response)
            }
        }
    }

    struct Boot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Boots a virtual machine.")

        @Argument(help: "VirtualBuddy virtual machine name.")
        var name: String

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(action: "boot", vmName: name, dryRun: dryRun)
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Requests a graceful virtual machine stop.")

        @Argument(help: "VirtualBuddy virtual machine name.")
        var name: String

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(action: "stop", vmName: name, dryRun: dryRun)
        }
    }

    struct ForceStop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "force-stop",
            abstract: "Immediately stops a virtual machine."
        )

        @Argument(help: "VirtualBuddy virtual machine name.")
        var name: String

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(action: "force-stop", vmName: name, dryRun: dryRun)
        }
    }

    struct ReconnectNetwork: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "reconnect-network",
            abstract: "Replaces a running virtual machine's network attachments."
        )

        @Argument(help: "VirtualBuddy virtual machine name.")
        var name: String

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(action: "reconnect-network", vmName: name, dryRun: dryRun)
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Force-restarts a virtual machine.")

        @Argument(help: "VirtualBuddy virtual machine name.")
        var name: String

        @Flag(help: "Confirms that the running virtual machine may be stopped immediately.")
        var force = false

        @Flag(help: "Print the automation URL without opening it.")
        var dryRun = false

        func validate() throws {
            guard force else {
                throw ValidationError("Restart requires --force.")
            }
        }

        func run() async throws {
            try VirtualBuddyAutomationDispatcher.dispatch(
                action: "restart",
                vmName: name,
                additionalQueryItems: [URLQueryItem(name: "force", value: "true")],
                dryRun: dryRun
            )
        }
    }
}

private enum VirtualBuddyAutomationDispatcher {
    private static let eventTimeout: TimeInterval = 10
    private static let responseTimeout: TimeInterval = 60
    private static let authorizationTimeout: TimeInterval = 5 * 60

    @discardableResult
    static func dispatch(
        action: String,
        vmName: String? = nil,
        additionalQueryItems: [URLQueryItem] = [],
        expectsResponse: Bool = false,
        dryRun: Bool
    ) throws -> String? {
        var components = URLComponents()
        components.scheme = "virtualbuddy"
        components.host = action
        components.queryItems = (vmName.map { [URLQueryItem(name: "name", value: $0)] } ?? [])
            + additionalQueryItems

        guard let url = components.url else {
            throw ValidationError("Couldn't construct the VirtualBuddy automation URL.")
        }

        if dryRun {
            print(url.absoluteString)
            return nil
        }

        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            throw ValidationError("Couldn't resolve the VirtualBuddy application identity.")
        }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)

        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kInternetEventClass),
            eventID: AEEventID(kAEGetURL),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(
            NSAppleEventDescriptor(string: url.absoluteString),
            forKeyword: AEKeyword(keyDirectObject)
        )

        if expectsResponse {
            event.setParam(
                NSAppleEventDescriptor(boolean: true),
                forKeyword: DeepLinkAppleEventProtocol.responseRequestedKeyword
            )
        }

        let timeout = action == "authorize" ? authorizationTimeout : (expectsResponse ? responseTimeout : eventTimeout)
        let reply = try event.sendEvent(
            options: [.waitForReply, .canInteract],
            timeout: timeout
        )

        if let errorNumber = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value,
           errorNumber != 0
        {
            let message = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue
                ?? "VirtualBuddy automation failed with error \(errorNumber)."
            throw ValidationError(message)
        }

        guard expectsResponse else { return nil }

        guard let response = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else {
            throw ValidationError("VirtualBuddy returned an empty response.")
        }

        return response
    }
}
