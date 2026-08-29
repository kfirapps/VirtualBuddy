import Cocoa
import OSLog

public enum DeepLinkAppleEventProtocol {
    public static let responseRequestedKeyword = AEKeyword(0x646C7271) // 'dlrq'
}

public typealias DeepLinkResponseHandler = @MainActor @Sendable (URL) async throws -> String

public final class DeepLinkSentinel: ObservableObject {
    private lazy var logger = Logger.deepLinkLogger(for: Self.self)

    public let authUI: DeepLinkAuthUI
    public let authStore: DeepLinkAuthStore
    public let managementStore: DeepLinkManagementStore
    private let responseHandler: DeepLinkResponseHandler?

    public init(
        authUI: DeepLinkAuthUI,
        authStore: DeepLinkAuthStore,
        managementStore: DeepLinkManagementStore,
        responseHandler: DeepLinkResponseHandler? = nil
    ) {
        self.authUI = authUI
        self.authStore = authStore
        self.managementStore = managementStore
        self.responseHandler = responseHandler
    }

    /// Sets the sentinel as the handler for URL scheme Apple Events.
    public func installAppleEventHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(DeepLinkSentinel.handleURLEvent(_:replyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    /// Delivers open URL events once they've been authenticated.
    /// Open URL requests that fail authentication are not delivered.
    public private(set) lazy var openURL: AsyncStream<URL> = {
        AsyncStream { [weak self] continuation in
            self?.onOpenURL = { url in
                continuation.yield(url)
            }
        }
    }()

    private var onOpenURL: (URL) -> Void = { _ in }

    @objc func handleURLEvent(_ event: NSAppleEventDescriptor, replyEvent: NSAppleEventDescriptor) {
        logger.debug(#function)

        guard let urlStr = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else {
            logger.fault("Failed to get string from URL open event")
            return
        }

        logger.debug("Handling URL \(urlStr)")

        guard let tokenDescriptor = event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.copy() as? NSAppleEventDescriptor else {
            logger.error("Missing Apple Event sender audit token in URL event")
            return
        }

        guard let url = URL(string: urlStr) else {
            logger.error("Invalid deep link URL: \"\(urlStr)\"")
            return
        }

        let client: DeepLinkClient
        do {
            client = try DeepLinkClient(auditTokenDescriptor: tokenDescriptor)
        } catch {
            logger.error("Failed to get client information: \(error, privacy: .public)")
            return
        }

        let suspensionID: NSAppleEventManager.SuspensionID? = if
            replyEvent.descriptorType != typeNull,
            event.paramDescriptor(forKeyword: DeepLinkAppleEventProtocol.responseRequestedKeyword)?.booleanValue == true
        {
            NSAppleEventManager.shared().suspendCurrentAppleEvent()
        } else {
            nil
        }

        Task {
            guard await authenticate(client: client, url: url) else {
                if let suspensionID {
                    finishSuspendedEvent(
                        suspensionID,
                        error: DeepLinkError("Deep link request was not authorized")
                    )
                }
                return
            }

            guard let suspensionID else {
                await MainActor.run {
                    onOpenURL(url)
                }
                return
            }

            guard let responseHandler else {
                finishSuspendedEvent(
                    suspensionID,
                    error: DeepLinkError("No response handler is installed")
                )
                return
            }

            do {
                let response = try await responseHandler(url)
                finishSuspendedEvent(suspensionID, response: response)
            } catch {
                finishSuspendedEvent(suspensionID, error: error)
            }
        }
    }

    private func finishSuspendedEvent(
        _ suspensionID: NSAppleEventManager.SuspensionID,
        response: String? = nil,
        error: Error? = nil
    ) {
        let manager = NSAppleEventManager.shared()
        let reply = manager.replyAppleEvent(forSuspensionID: suspensionID)

        if let error {
            reply.setParam(
                NSAppleEventDescriptor(int32: Int32(errAEEventFailed)),
                forKeyword: AEKeyword(keyErrorNumber)
            )
            reply.setParam(
                NSAppleEventDescriptor(string: error.localizedDescription),
                forKeyword: AEKeyword(keyErrorString)
            )
        } else if let response {
            reply.setParam(
                NSAppleEventDescriptor(string: response),
                forKeyword: AEKeyword(keyDirectObject)
            )
        }

        manager.resume(withSuspensionID: suspensionID)
    }

    func storeDescriptor(_ descriptor: DeepLinkClientDescriptor, with authorization: DeepLinkClientAuthorization = .undetermined) async {
        do {
            var updatedDescriptor = descriptor
            updatedDescriptor.authorization = authorization

            try await managementStore.insert(updatedDescriptor)
        } catch {
            logger.warning("Failed to store management descriptor: \(error, privacy: .public)")
        }
    }

    func setAuthorization(_ result: DeepLinkClientAuthorization, for client: DeepLinkClient, descriptor: DeepLinkClientDescriptor) async {
        do {
            try await authStore.setAuthorization(result, for: client)

            /// Update the client management descriptor with the new authorization.
            await storeDescriptor(descriptor, with: result)
        } catch {
            logger.warning("Failed to store authorization decision: \(error, privacy: .public)")
        }
    }

    public func setAuthorization(_ result: DeepLinkClientAuthorization, for descriptor: DeepLinkClientDescriptor) async throws {
        let client = try DeepLinkClient(url: descriptor.url)

        try await authStore.setAuthorization(result, for: client)

        /// Update the client management descriptor with the new authorization.
        await storeDescriptor(descriptor, with: result)
    }

    private func authenticate(client: DeepLinkClient, url: URL) async -> Bool {
        let clientDescriptor = DeepLinkClientDescriptor(client: client)

        do {
            /// Store an initial entry for the client descriptor if it doesn't exist yet.
            let descriptorExists = await managementStore.hasDescriptor(with: clientDescriptor.id)
            if !descriptorExists {
                try await managementStore.insert(clientDescriptor)
            }
        } catch {
            logger.warning("Failed to store management descriptor before auth: \(error, privacy: .public)")
        }

        let request = OpenDeepLinkRequest(url: url, client: clientDescriptor)

        do {
            var authorization = await existingAuthorization(for: client)

            switch authorization {
            case .undetermined:
                logger.debug("No existing authorization for \(client.designatedRequirement), prompting")

                authorization = try await authUI.presentDeepLinkAuth(for: request)

                guard authorization != .undetermined else {
                    logger.warning("Auth UI ended with undetermined authorization, denying current request without modifying auth store")
                    return false
                }

                await setAuthorization(authorization, for: client, descriptor: clientDescriptor)
            case .authorized:
                logger.debug("Got existing client authorization for \(client.designatedRequirement)")
            case .denied:
                logger.warning("Denying open URL: client authorization denied for \(client.designatedRequirement)")
                return false
            }

            /// Just being extra paranoid here.
            guard authorization != .denied else { return false }

            logger.notice("Successfully authenticated deep link request for opening \(url)")

            return true
        } catch {
            logger.error("Deep link authentication failed: \(error, privacy: .public)")
            return false
        }
    }

    private func existingAuthorization(for client: DeepLinkClient) async -> DeepLinkClientAuthorization {
        let auth = await authStore.authorization(for: client)

        guard auth == .authorized else { return auth }

        do {
            try await client.validate()

            return .authorized
        } catch {
            logger.warning("Client signature validated for \(client.designatedRequirement), prompting again. Error: \(error, privacy: .public)")

            return .undetermined
        }
    }
}

extension NSAppleEventDescriptor: @retroactive @unchecked Sendable { }
