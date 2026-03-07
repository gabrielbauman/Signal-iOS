//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Intents
import LibSignalClient
import SignalServiceKit

class SendMessageIntentHandler: NSObject, INSendMessageIntentHandling {

    private let environment: IntentsEnvironment

    init(environment: IntentsEnvironment) {
        self.environment = environment
        super.init()
    }

    // MARK: - Resolve Recipients

    func resolveRecipients(for intent: INSendMessageIntent, with completion: @escaping ([INSendMessageRecipientResolutionResult]) -> Void) {
        Task { @MainActor in
            do {
                try await environment.ensureReady()
            } catch {
                completion([.unsupported(forReason: .noAccount)])
                return
            }

            guard isEnabled() else {
                completion([.unsupported(forReason: .noAccount)])
                return
            }

            guard let recipients = intent.recipients, !recipients.isEmpty else {
                completion([.needsValue()])
                return
            }

            var results = [INSendMessageRecipientResolutionResult]()
            let databaseStorage = SSKEnvironment.shared.databaseStorageRef

            for recipient in recipients {
                guard let displayName = recipient.displayName, !displayName.isEmpty else {
                    results.append(.needsValue())
                    continue
                }

                let matches = databaseStorage.read { tx in
                    self.findContacts(named: displayName, tx: tx)
                }

                switch matches.count {
                case 0:
                    results.append(.unsupported(forReason: .noAccount))
                case 1:
                    results.append(.success(with: matches[0]))
                default:
                    results.append(.disambiguation(with: matches))
                }
            }

            completion(results)
        }
    }

    // MARK: - Resolve Content

    func resolveContent(for intent: INSendMessageIntent, with completion: @escaping (INStringResolutionResult) -> Void) {
        if let text = intent.content, !text.isEmpty {
            completion(.success(with: text))
        } else {
            completion(.needsValue())
        }
    }

    // MARK: - Confirm

    func confirm(intent: INSendMessageIntent, completion: @escaping (INSendMessageIntentResponse) -> Void) {
        Task { @MainActor in
            do {
                try await environment.ensureReady()
            } catch {
                completion(INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil))
                return
            }

            guard isEnabled() else {
                completion(INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil))
                return
            }

            let hasLocalIdentifiers = SSKEnvironment.shared.databaseStorageRef.read { tx in
                DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: tx) != nil
            }

            guard hasLocalIdentifiers else {
                completion(INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil))
                return
            }

            completion(INSendMessageIntentResponse(code: .ready, userActivity: nil))
        }
    }

    // MARK: - Handle

    func handle(intent: INSendMessageIntent, completion: @escaping (INSendMessageIntentResponse) -> Void) {
        Task { @MainActor in
            do {
                try await environment.ensureReady()

                guard isEnabled() else {
                    completion(INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil))
                    return
                }

                try await self.sendMessage(intent: intent)
                completion(INSendMessageIntentResponse(code: .success, userActivity: nil))
            } catch {
                Logger.error("Failed to send message via Siri: \(type(of: error))")
                completion(INSendMessageIntentResponse(code: .failure, userActivity: nil))
            }
        }
    }

    // MARK: - Private

    /// Must only be called after `environment.ensureReady()`.
    private func isEnabled() -> Bool {
        return SSKEnvironment.shared.databaseStorageRef.read { tx in
            SSKPreferences.areSiriActionsEnabled(transaction: tx)
        }
    }

    private func sendMessage(intent: INSendMessageIntent) async throws {
        guard let messageContent = intent.content, !messageContent.isEmpty else {
            throw IntentHandlerError.missingContent
        }

        guard let recipient = intent.recipients?.first,
              let personHandle = recipient.personHandle?.value else {
            throw IntentHandlerError.missingRecipient
        }

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef

        let address: SignalServiceAddress
        if let handle = recipient.personHandle, handle.type == .phoneNumber, let value = handle.value {
            address = SignalServiceAddress(phoneNumber: value)
        } else if let serviceId = try? ServiceId.parseFrom(serviceIdString: personHandle) {
            address = SignalServiceAddress(serviceId)
        } else {
            throw IntentHandlerError.contactNotFound
        }

        let thread: TSContactThread = databaseStorage.write { tx in
            TSContactThread.getOrCreateThread(withContactAddress: address, transaction: tx)
        }

        let messageTimestamp = MessageTimestampGenerator.sharedInstance.generateTimestamp()
        let messageBody = MessageBody(text: messageContent, ranges: .empty)

        let validatedBody = try await DependenciesBridge.shared.attachmentContentValidator
            .prepareOversizeTextIfNeeded(messageBody)

        let unpreparedMessage = databaseStorage.read { tx in
            UnpreparedOutgoingMessage.build(
                thread: thread,
                timestamp: messageTimestamp,
                messageBody: validatedBody,
                quotedReplyDraft: nil,
                linkPreviewDataSource: nil,
                transaction: tx,
            )
        }

        // Enqueue the message for sending. Note: this enqueues the send job
        // but does not wait for delivery confirmation, matching the main app's
        // fire-and-forget pattern for message sends.
        var preparationFailed = false
        await databaseStorage.awaitableWrite { tx in
            do {
                let preparedMessage = try unpreparedMessage.prepare(tx: tx)
                _ = SSKEnvironment.shared.messageSenderJobQueueRef.add(
                    .promise,
                    message: preparedMessage,
                    transaction: tx,
                )
            } catch {
                owsFailDebug("Failed to prepare message for Siri send")
                preparationFailed = true
            }
        }
        if preparationFailed {
            throw IntentHandlerError.messagePreparationFailed
        }
    }

    private func findContacts(named name: String, tx: DBReadTransaction) -> [INPerson] {
        let normalizedName = name.lowercased()
        var matches = [INPerson]()

        SignalAccount.anyEnumerate(transaction: tx) { signalAccount, _ in
            let fullName = signalAccount.fullName.lowercased()
            let givenName = signalAccount.givenName.lowercased()
            let familyName = signalAccount.familyName.lowercased()
            let nickname = signalAccount.nickname.lowercased()

            let isMatch = fullName.contains(normalizedName)
                || givenName.contains(normalizedName)
                || familyName.contains(normalizedName)
                || (!nickname.isEmpty && nickname.contains(normalizedName))

            if isMatch {
                let address: SignalServiceAddress
                if let serviceId = signalAccount.recipientServiceId {
                    address = SignalServiceAddress(serviceId)
                } else if let phoneNumber = signalAccount.recipientPhoneNumber {
                    address = SignalServiceAddress(phoneNumber: phoneNumber)
                } else {
                    return
                }

                // Never expose blocked or hidden contacts to Siri.
                if SSKEnvironment.shared.blockingManagerRef.isAddressBlocked(address, transaction: tx) {
                    return
                }
                if DependenciesBridge.shared.recipientHidingManager.isHiddenAddress(address, tx: tx) {
                    return
                }

                let handle: INPersonHandle
                if let phoneNumber = signalAccount.recipientPhoneNumber {
                    handle = INPersonHandle(value: phoneNumber, type: .phoneNumber, label: nil)
                } else {
                    handle = INPersonHandle(value: address.serviceIdUppercaseString, type: .unknown, label: nil)
                }

                var nameComponents = PersonNameComponents()
                nameComponents.givenName = signalAccount.givenName
                nameComponents.familyName = signalAccount.familyName

                let person = INPerson(
                    personHandle: handle,
                    nameComponents: nameComponents,
                    displayName: signalAccount.fullName,
                    image: nil,
                    contactIdentifier: nil,
                    customIdentifier: nil,
                    isMe: false,
                    suggestionType: .none,
                )
                matches.append(person)
            }
        }

        return matches
    }

    enum IntentHandlerError: Error {
        case missingContent
        case missingRecipient
        case contactNotFound
        case messagePreparationFailed
    }
}
