//
//  NWC.swift
//  Avocadough
//
//  Created by Thomas Rademaker on 12/27/24.
//

import SwiftUI
import NostrKit
import CoreNostr
import Vault

enum NWCError: Error {
    /// The keychain holds no pairing secret, so this device isn't paired with a wallet.
    case noSecret
    /// The keychain couldn't be read just now, for example while the device is locked.
    /// It says nothing about whether a pairing exists.
    case secretUnavailable
    case failedToSaveSecret
    case notConnected
    case failedToParse
    case nostrKit(Error)
}

extension NWCError {
    /// Classifies a failure to read the pairing secret: only "no such item" means there
    /// is no secret. Anything else is the keychain being unavailable.
    init(readingSecret error: any Error) {
        self = (error as? VaultError) == .itemNotFound ? .noSecret : .secretUnavailable
    }

    /// Whether the failure proves the stored pairing can never connect, which is the only
    /// reason to remove it without being asked. An unreachable relay, a wallet that
    /// doesn't answer, and a locked keychain all clear up by themselves, and a deleted
    /// pairing can only be replaced by a new code from the wallet.
    var invalidatesPairing: Bool {
        switch self {
        case .noSecret:
            true
        case .secretUnavailable, .failedToSaveSecret, .notConnected, .failedToParse, .nostrKit:
            false
        }
    }

    /// Whether a payment that ended in this failure may have been made all the same.
    ///
    /// That is the case when the wallet was asked and said nothing: it didn't answer in
    /// time, or the connection was lost while its answer was awaited. Such a payment
    /// has to be looked up before it is called failed. Telling the user it failed
    /// invites them to pay a second time.
    ///
    /// A request that no relay took never reached the wallet, and a wallet that answers
    /// with an error has said what happened: neither leaves anything unknown.
    var leavesPaymentOutcomeUnknown: Bool {
        guard case .nostrKit(let underlying) = self else { return false }

        if let failure = underlying as? WalletConnectManager.RequestFailure {
            return failure.isOutcomeUnknown
        }
        // How NostrKit 6 reported a wallet that didn't answer in time.
        if case .timeout? = underlying as? RelayError {
            return true
        }
        return false
    }
}

/// Custom response type to maintain API compatibility with existing code.
/// NostrKit's makeInvoice returns only the invoice string, but callers expect
/// both invoice and paymentHash.
struct MakeInvoiceResponse: Sendable, Hashable {
    let invoice: String
    let paymentHash: String
}

@Observable
@MainActor
class NWC {
    private let walletManager = WalletConnectManager()
    private let diagnostics: DiagnosticsLog
    private var storedUri: String?
    var hasConnected = false
    /// Whether a connection attempt is in flight.
    private(set) var isConnecting = false

    init(diagnostics: DiagnosticsLog = .shared) {
        self.diagnostics = diagnostics
    }

    /// Tears down the wallet connection and forgets its credentials everywhere they
    /// live: the connections NostrKit persists in its own keychain service (each one
    /// carries the client secret) and the app's copy of the secret.
    func logout() async {
        hasConnected = false
        storedUri = nil

        for connection in walletManager.connections {
            await walletManager.removeConnection(connection)
        }
        await walletManager.disconnect()

        try? await Vault.shared.delete(configuration: .nwcSecret)
    }

    /// Real-time wallet events (e.g. payment received/sent).
    ///
    /// Wallets that don't support NIP-47 notifications produce no events, so callers
    /// should also poll as a fallback.
    var events: AsyncStream<NWCEvent> {
        walletManager.events
    }

    /// Parse NWC URI and save secret to keychain
    /// - Parameter code: The nostr+walletconnect:// URI string
    /// - Returns: NWCConnection with pubKey, relay, and optional lud16
    func parseWalletCode(_ code: String) async throws(NWCError) -> NWCConnection {
        guard let uri = NWCConnectionURI(from: code) else {
            throw .failedToParse
        }

        // Save the secret to keychain
        try await saveSecret(uri.secret)

        // Store the full URI for later connection
        storedUri = code

        // Return first relay (NWC typically uses single relay)
        let relay = uri.relays.first ?? ""

        return NWCConnection(
            pubKey: uri.walletPubkey,
            relay: relay,
            lud16: uri.lud16
        )
    }

    /// Initialize and connect the NWC client
    ///
    /// Safe to call again after a failure: it is how a connection that couldn't be made
    /// at launch is retried once the network is back.
    /// - Parameters:
    ///   - pubKey: The wallet's public key (hex string)
    ///   - relay: The relay URL
    ///   - lud16: Optional lightning address
    /// - Throws: `NWCError.noSecret` when the keychain holds no pairing secret. Every other
    ///   error leaves the pairing usable; see `NWCError.invalidatesPairing`.
    func initializeNWCClient(pubKey: String, relay: String, lud16: String?) async throws(NWCError) {
        // Prevent multiple connections
        guard !hasConnected else { return }
        let secret = try await storedSecret()

        // Reconstruct URI from components if we don't have it stored
        let uri = storedUri ?? buildUri(pubKey: pubKey, relay: relay, secret: secret, lud16: lud16)

        isConnecting = true
        defer { isConnecting = false }

        do {
            try await walletManager.connect(uri: uri)
            hasConnected = true
            diagnostics.record(.wallet, "Connected to the NWC wallet", detail: "relay \(relay) · wallet \(pubKey.prefix(8))…")
        } catch {
            diagnostics.record(.wallet, "The NWC connection failed", detail: String(describing: error))
            throw .nostrKit(error)
        }
    }

    /// Get wallet information
    /// - Returns: WalletInfo containing alias, network, methods, etc.
    func getInfo() async throws(NWCError) -> WalletConnectManager.WalletInfo {
        do {
            return try await walletManager.getInfo()
        } catch {
            diagnostics.record(.wallet, "get_info failed", detail: String(describing: error))
            throw .nostrKit(error)
        }
    }

    /// Get wallet balance in millisatoshis
    /// - Returns: Balance as UInt64 (converted from NostrKit's Int64)
    func getBalance() async throws(NWCError) -> UInt64 {
        do {
            let balance = try await walletManager.getBalance()
            return UInt64(max(0, balance))
        } catch {
            diagnostics.record(.wallet, "get_balance failed", detail: String(describing: error))
            throw .nostrKit(error)
        }
    }

    /// Pay a BOLT11 invoice
    /// - Parameter invoice: The BOLT11 invoice string
    /// - Returns: PaymentResult with preimage and fees
    @discardableResult
    func payInvoice(_ invoice: String) async throws(NWCError) -> WalletConnectManager.PaymentResult {
        do {
            let result = try await walletManager.payInvoice(invoice)
            diagnostics.record(.wallet, "pay_invoice succeeded", detail: "fees \(result.feesPaid ?? 0) msat")
            return result
        } catch {
            diagnostics.record(.wallet, "pay_invoice failed", detail: String(describing: error))
            throw .nostrKit(error)
        }
    }

    /// Looks up an invoice or payment the wallet knows about.
    /// - Parameter paymentHash: The payment hash (hex), which identifies both an invoice
    ///   the wallet issued and a payment it made.
    func lookupInvoice(paymentHash: String) async throws(NWCError) -> WalletConnectManager.InvoiceLookupResult {
        do {
            let result = try await walletManager.lookupInvoice(paymentHash: paymentHash)
            let state = result.state.map { "\($0)" } ?? "unknown"
            diagnostics.record(.wallet, "lookup_invoice found the payment in state \(state)", detail: "payment hash \(paymentHash)")
            return result
        } catch {
            diagnostics.record(.wallet, "lookup_invoice failed", detail: String(describing: error))
            throw .nostrKit(error)
        }
    }

    /// Create a new invoice
    /// - Parameters:
    ///   - amount: Amount in millisatoshis
    ///   - description: Optional invoice description
    ///   - descriptionHash: Optional description hash (not supported by NostrKit - ignored)
    ///   - expiry: Optional expiry in seconds
    /// - Returns: MakeInvoiceResponse with invoice and payment hash
    func makeInvoice(
        amount: UInt64,
        description: String?,
        descriptionHash: String?,
        expiry: UInt64?
    ) async throws(NWCError) -> MakeInvoiceResponse {
        do {
            let invoice = try await walletManager.makeInvoice(
                amount: Int64(amount),
                description: description,
                expiry: expiry.map { Int($0) }
            )

            // Look up the invoice to get the payment hash
            let lookupResult = try await walletManager.lookupInvoice(invoice: invoice)

            return MakeInvoiceResponse(
                invoice: invoice,
                paymentHash: lookupResult.paymentHash
            )
        } catch {
            throw .nostrKit(error)
        }
    }

    /// List transactions
    /// - Parameters:
    ///   - from: Start date
    ///   - until: End date
    ///   - limit: Maximum number of transactions
    ///   - offset: Pagination offset
    ///   - unpaid: Include unpaid invoices (the wallet's default is to leave them out)
    ///   - transactionType: Only incoming or only outgoing; `nil` returns both
    /// - Returns: Array of NWCTransaction
    func listTransactions(
        from: Date?,
        until: Date?,
        limit: UInt64?,
        offset: UInt64?,
        unpaid: Bool?,
        transactionType: NWCTransactionType?
    ) async throws(NWCError) -> [NWCTransaction] {
        do {
            return try await walletManager.listTransactions(
                from: from,
                until: until,
                limit: limit.map { Int($0) },
                offset: offset.map { Int($0) },
                unpaid: unpaid,
                type: transactionType
            )
        } catch {
            throw .nostrKit(error)
        }
    }

    // MARK: - Secret Management

    private func storedSecret() async throws(NWCError) -> String {
        do {
            return try await Vault.shared.read(configuration: .nwcSecret)
        } catch {
            let failure = NWCError(readingSecret: error)
            diagnostics.record(.wallet, "Couldn't read the wallet secret from the keychain", detail: String(describing: error))
            throw failure
        }
    }

    private func saveSecret(_ secret: String) async throws(NWCError) {
        do {
            try await Vault.shared.save(secret, configuration: .nwcSecret)
        } catch {
            throw .failedToSaveSecret
        }
    }

    // MARK: - Helpers

    private func buildUri(pubKey: String, relay: String, secret: String, lud16: String?) -> String {
        var components = URLComponents()
        components.scheme = "nostr+walletconnect"
        components.host = pubKey

        var queryItems = [
            URLQueryItem(name: "relay", value: relay),
            URLQueryItem(name: "secret", value: secret)
        ]

        if let lud16 {
            queryItems.append(URLQueryItem(name: "lud16", value: lud16))
        }

        components.queryItems = queryItems
        return components.string ?? "nostr+walletconnect://\(pubKey)?relay=\(relay)&secret=\(secret)"
    }
}

// MARK: - Environment Integration

@MainActor
private struct NWCKey: @preconcurrency EnvironmentKey {
    static let defaultValue = NWC()
}

extension EnvironmentValues {
    var nwc: NWC {
        get { self[NWCKey.self] }
        set { self[NWCKey.self] = newValue }
    }
}
