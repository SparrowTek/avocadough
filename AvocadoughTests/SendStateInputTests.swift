//
//  SendStateInputTests.swift
//  AvocadoughTests
//

import Testing
import Foundation
import AvocadoughKit
@testable import Avocadough

@MainActor
struct SendStateInputTests {
    /// Valid under LDK, but issued in 2024 and long expired.
    private let expiredInvoice = "lnbc20u1pn2hnhmpp5hf964hhc77lf4vjpltdnuma0fdl2pp2afagzueg8h2gv8x2ju5tqdpzw3jhxarfdenjqnzyfvsxjm3qgfhk7um50gcqzzsxqyz5vqsp5a8ayrhgzyhgce6y49m9z5ypvngslkkajjfz8dx3qeg94gtl6dg9q9qxpqysgq53s3ddmvy0x2lq3jm06lh9eul0w8mtmgpct09g68uuketgw2xvsyfwmm6qjj9t7hrtu8ul859c93ggaz69quj9ltpszt4022cca6znsq9v2lmp"

    private func makeState() -> SendState {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SendStateInputTests-\(UUID().uuidString)")
        let diagnostics = DiagnosticsLog(store: DiagnosticsStore(directory: directory))
        return SendState(parentState: WalletState(parentState: AppState()), diagnostics: diagnostics)
    }

    @Test("A wrapped invoice reaches LDK instead of the address flow")
    func wrappedInvoiceIsRecognised() {
        let state = makeState()
        state.continueWithInput("LIGHTNING:" + expiredInvoice.uppercased())

        // LDK parsed it (an address would have been pushed blindly); it was then
        // rejected for being expired rather than misrouted.
        #expect(state.path.isEmpty)
        #expect(state.errorMessage == "That Lightning invoice has expired. Ask for a new one and try again.")
    }

    @Test("A malformed invoice is reported instead of treated as an address")
    func malformedInvoice() {
        let state = makeState()
        state.continueWithInput("lnbc1notaninvoice")

        #expect(state.path.isEmpty)
        #expect(state.errorMessage == "That Lightning invoice couldn't be read. Ask for a new one and try again.")
    }

    @Test("An on-chain-only URI is rejected")
    func onChainOnly() {
        let state = makeState()
        state.continueWithInput("bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq?amount=0.001")

        #expect(state.path.isEmpty)
        #expect(state.errorMessage != nil)
    }

    @Test("Empty input is rejected")
    func emptyInput() {
        let state = makeState()
        state.continueWithInput("   ")

        #expect(state.path.isEmpty)
        #expect(state.errorMessage != nil)
    }

    @Test("The rejection of empty input offers a handle only while handles can be paid")
    func emptyInputNamesWhatIsAccepted() {
        let state = makeState()
        state.continueWithInput("   ")

        #expect(state.errorMessage == (
            Build.Constants.ATProto.isEnabled
                ? "Enter an invoice, Lightning address, LNURL, or @handle."
                : "Enter an invoice, Lightning address, or LNURL."
        ))
    }

    @Test("A Lightning address goes to the invoice lookup flow")
    func lightningAddress() {
        let state = makeState()
        state.continueWithInput("lightning:alice@getalby.com")

        #expect(state.path == [.getLightningAddressDetails("alice@getalby.com")])
        #expect(state.errorMessage == nil)
    }

    @Test("A scanned recipient replaces the scanner on the stack")
    func scannedRecipientReplacesScanner() {
        let state = makeState()
        state.path = [.scanQR]
        state.foundQRCode("alice@getalby.com")

        #expect(state.path == [.getLightningAddressDetails("alice@getalby.com")])
    }

    @Test("A failed scan pops the scanner so the error is visible")
    func failedScanPopsScanner() {
        let state = makeState()
        state.path = [.scanQR]
        state.foundQRCode("bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq")

        #expect(state.path.isEmpty)
        #expect(state.errorMessage != nil)
    }

    @Test("Starting from a URI resets any earlier navigation")
    func startResetsPath() {
        let state = makeState()
        state.path = [.getLightningAddressDetails("bob@getalby.com")]
        state.start(with: "lightning:alice@getalby.com")

        #expect(state.path == [.getLightningAddressDetails("alice@getalby.com")])
    }

    @Test("A rejected scan leaves a diagnostics trail that starts with the raw payload")
    func rejectedScanIsLogged() {
        let state = makeState()
        state.path = [.scanQR]
        state.foundQRCode("bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq")

        let events = state.diagnostics.events
        #expect(events.first?.summary == "Received a scanned code")
        #expect(events.first?.detail == "bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq")
        #expect(events.map(\.summary).contains("Rejected input: on-chain only"))
        #expect(events.map(\.summary).contains("Popped the scanner so the error alert can show"))
    }

    @Test("An accepted scan records what replaced the scanner")
    func acceptedScanIsLogged() {
        let state = makeState()
        state.path = [.scanQR]
        state.foundQRCode("alice@getalby.com")

        #expect(state.diagnostics.events.last?.summary == "Replaced the top screen with the lightning address screen")
    }

    // MARK: - AT Protocol identities

    // The handle route exists only while `Build.Constants.ATProto.isEnabled` is on, and
    // the tests that need it run only then. `atIdentifierIsNotResolvedWhileSwitchedOff`
    // pins where the same input goes while it is off.

    @Test(
        "AT Protocol identifiers go to the identity lookup",
        .enabled(if: Build.Constants.ATProto.isEnabled),
        arguments: [
            ("@alice.bsky.social", "alice.bsky.social"),
            ("alice.bsky.social", "alice.bsky.social"),
            ("  @alice.bsky.social\n", "alice.bsky.social"),
            ("lightning:@alice.bsky.social", "alice.bsky.social"),
            ("did:plc:ewvi7nxzyoun6zhxrhs64oiz", "did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
        ]
    )
    func atIdentifierIsResolved(input: String, identifier: String) {
        let state = makeState()
        state.continueWithInput(input)

        #expect(state.path == [.resolveIdentity(identifier)])
        #expect(state.errorMessage == nil)
    }

    @Test(
        "With the AT Protocol features off, an identifier goes to the Lightning address flow as typed",
        .enabled(if: !Build.Constants.ATProto.isEnabled),
        arguments: [
            ("@alice.bsky.social", "@alice.bsky.social"),
            ("alice.bsky.social", "alice.bsky.social"),
            ("  @alice.bsky.social\n", "@alice.bsky.social"),
            ("lightning:@alice.bsky.social", "@alice.bsky.social"),
            ("did:plc:ewvi7nxzyoun6zhxrhs64oiz", "did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
        ]
    )
    func atIdentifierIsNotResolvedWhileSwitchedOff(input: String, recipient: String) {
        let state = makeState()
        state.continueWithInput(input)

        #expect(state.path == [.getLightningAddressDetails(recipient)])
        #expect(state.errorMessage == nil)
        #expect(!state.diagnostics.events.map(\.summary).contains("Treating the input as an AT Protocol identity to resolve"))
    }

    @Test("A scanned handle replaces the scanner with the identity lookup", .enabled(if: Build.Constants.ATProto.isEnabled))
    func scannedHandleReplacesScanner() {
        let state = makeState()
        state.path = [.scanQR]
        state.foundQRCode("@alice.bsky.social")

        #expect(state.path == [.resolveIdentity("alice.bsky.social")])
        #expect(state.diagnostics.events.last?.summary == "Replaced the top screen with the identity lookup screen")
    }

    @Test("A resolved identity swaps the lookup for the Lightning address flow", .enabled(if: Build.Constants.ATProto.isEnabled))
    func identityResolvedSwapsLookup() {
        let state = makeState()
        state.continueWithInput("@alice.bsky.social")

        let identity = PaymentIdentity(did: "did:plc:alice", handle: "alice.bsky.social", pdsEndpoint: "https://pds.example.com")
        state.identityResolved(identity, lightningAddress: "alice@getalby.com")

        #expect(state.path == [.getLightningAddressDetails("alice@getalby.com")])
        #expect(state.resolvedIdentity == identity)
    }

    @Test("A resolution that lands after the user backed out is ignored")
    func lateIdentityResolutionIsIgnored() {
        let state = makeState()
        state.continueWithInput("@alice.bsky.social")
        state.path.removeAll()

        let identity = PaymentIdentity(did: "did:plc:alice", handle: "alice.bsky.social", pdsEndpoint: "https://pds.example.com")
        state.identityResolved(identity, lightningAddress: "alice@getalby.com")

        #expect(state.path.isEmpty)
        #expect(state.resolvedIdentity == nil)
    }

    @Test("New input clears the identity from an earlier lookup", .enabled(if: Build.Constants.ATProto.isEnabled))
    func newInputClearsResolvedIdentity() {
        let state = makeState()
        state.continueWithInput("@alice.bsky.social")
        state.identityResolved(
            PaymentIdentity(did: "did:plc:alice", handle: "alice.bsky.social", pdsEndpoint: "https://pds.example.com"),
            lightningAddress: "alice@getalby.com"
        )

        state.start(with: "bob@getalby.com")

        #expect(state.resolvedIdentity == nil)
        #expect(state.path == [.getLightningAddressDetails("bob@getalby.com")])
    }
}
