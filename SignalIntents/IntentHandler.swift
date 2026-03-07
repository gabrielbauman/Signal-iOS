//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Intents
import SignalServiceKit

private let globalEnvironment = IntentsEnvironment()

final class IntentHandler: INExtension {
    override func handler(for intent: INIntent) -> Any {
        if intent is INSendMessageIntent {
            return SendMessageIntentHandler(environment: globalEnvironment)
        }
        return self
    }
}
