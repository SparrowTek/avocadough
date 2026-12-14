//
//  PaymentOutcomeTests.swift
//  AvocadoughTests
//

import Foundation
import NostrKit
import Testing
@testable import Avocadough

/// A payment the wallet never answered for may have been made. Calling it failed invites
/// the user to pay a second time, so the send screen looks it up first, and this is
/// the rule it goes by.
@Suite("Payments the wallet didn't answer for")
struct PaymentOutcomeTests {
    // NostrKit has an `NWCError` of its own: the wallet's answer when it refuses.
    private typealias Failure = Avocadough.NWCError

    @Test(
        "A wallet that was asked and said nothing may have paid",
        arguments: [WalletConnectManager.RequestFailure.timedOut, .connectionLost]
    )
    func unanswered(failure: WalletConnectManager.RequestFailure) {
        #expect(Failure.nostrKit(failure).leavesPaymentOutcomeUnknown)
    }

    @Test("A request no relay took never reached the wallet")
    func neverSent() {
        let failure = Failure.nostrKit(WalletConnectManager.RequestFailure.notSent)

        #expect(!failure.leavesPaymentOutcomeUnknown)
    }

    @Test("The timeout NostrKit 6 reported still counts as no answer")
    func relayTimeout() {
        #expect(Failure.nostrKit(RelayError.timeout).leavesPaymentOutcomeUnknown)
    }

    @Test("A wallet that answered with an error has said what happened")
    func walletRefused() {
        let refusals = [
            NostrKit.NWCError(code: .insufficientBalance, message: "not enough sats"),
            NostrKit.NWCError(code: .paymentFailed, message: "no route"),
            NostrKit.NWCError(code: .other, message: "something else")
        ]

        for refusal in refusals {
            #expect(!Failure.nostrKit(refusal).leavesPaymentOutcomeUnknown, "\(refusal.code)")
        }
    }

    @Test("Other failures on the way to the wallet leave nothing unknown")
    func otherFailures() {
        let failures: [Failure] = [
            .nostrKit(RelayError.notConnected),
            .nostrKit(RelayError.eventRejected(reason: "blocked")),
            .noSecret,
            .secretUnavailable,
            .failedToSaveSecret,
            .notConnected,
            .failedToParse
        ]

        for failure in failures {
            #expect(!failure.leavesPaymentOutcomeUnknown, "\(failure)")
        }
    }
}
