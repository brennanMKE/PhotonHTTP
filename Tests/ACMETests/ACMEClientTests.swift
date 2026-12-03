@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing

/// ``ACMEClient`` end to end against ``FakeACMEServer``, which verifies every JWS signature,
/// URL and nonce. No network.
@Suite struct ACMEClientTests {
    static var fast: ACMEClient.Options {
        var options = ACMEClient.Options()
        options.pollInterval = .milliseconds(1)
        options.maxPollInterval = .milliseconds(5)
        options.maxPollAttempts = 20
        return options
    }

    static func make(faults: FakeACMEServer.Faults = .init(), responder: MemoryResponder = MemoryResponder(),
                     key: P256.Signing.PrivateKey = .init()) throws -> (ACMEClient, FakeACMEServer, MemoryResponder) {
        let server = try FakeACMEServer(faults: faults, lookup: { responder.lookup($0) })
        let client = ACMEClient(directory: ACMEDirectoryURL("\(FakeACMEServer.base)/directory"), accountKey: key,
                                transport: server, options: fast)
        return (client, server, responder)
    }

    @Test(.timeLimit(.minutes(1)))
    func registersAndIssuesForTwoNames() async throws {
        let (client, server, responder) = try Self.make()
        let account = try await client.register(contact: ["mailto:ops@a.example"], termsOfServiceAgreed: true)
        #expect(account.status == .valid && account.contact == ["mailto:ops@a.example"])
        #expect(client.accountURL == account.url)

        let certificateKey = P256.Signing.PrivateKey()
        let chain = try await client.issue(names: ["a.example", "b.example"], certificateKey: certificateKey, responder: responder)
        #expect(chain.certificates == server.chain)
        #expect(try PEM.certificates(in: chain.pem) == server.chain)
        #expect(chain.accountURL == account.url)
        #expect(server.state.withLock { $0.rejectedSignatures } == 0)

        // Each challenge was presented, then removed.
        let events = responder.events.withLock { $0 }
        #expect(events.filter { $0.hasPrefix("present") }.count == 2)
        #expect(events.filter { $0.hasPrefix("cleanUp") }.count == 2)
        #expect(responder.served.withLock { $0.isEmpty })

        // The CSR the CA got names both identifiers and carries the certificate key.
        let csr = try #require(server.state.withLock { $0.orders.values.first?.csr })
        let spki = ECKeyEncoding.subjectPublicKeyInfo(certificateKey.publicKey)
        #expect(csr.firstRange(of: spki) != nil)
        #expect(csr.firstRange(of: Array("b.example".utf8)) != nil)

        // One newNonce for the whole session: every response's Replay-Nonce feeds the next POST.
        #expect(server.log.filter { $0 == "HEAD /nonce" }.count == 1)
        #expect(server.log.filter { $0 == "GET /directory" }.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func secondOrderReusesDirectoryNonceAndAccount() async throws {
        let (client, server, responder) = try Self.make()
        _ = try await client.register(termsOfServiceAgreed: true)
        _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
        let before = server.log.count
        _ = try await client.issue(names: ["c.example"], certificateKey: .init(), responder: responder)
        let second = server.log.dropFirst(before)
        #expect(!second.contains("GET /directory"))
        #expect(!second.contains("HEAD /nonce"))
        #expect(!second.contains("POST /account"))
        #expect(second.first == "POST /order")
    }

    @Test(.timeLimit(.minutes(1)))
    func issueWithoutAKnownAccountLooksItUp() async throws {
        let key = P256.Signing.PrivateKey()
        let (first, server, responder) = try Self.make(key: key)
        let account = try await first.register(termsOfServiceAgreed: true)
        let second = ACMEClient(directory: first.directoryURL, accountKey: key, transport: server, options: Self.fast)
        _ = try await second.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
        #expect(second.accountURL == account.url)
        #expect(try await second.lookupAccount().url == account.url)
    }

    @Test(.timeLimit(.minutes(1)))
    func lookupWithoutAnAccount() async throws {
        let (client, _, _) = try Self.make()
        await #expect {
            _ = try await client.lookupAccount()
        } throws: { ($0 as? ACMEError)?.problem?.kind == .accountDoesNotExist }
        #expect(client.accountURL == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func badNonceIsRetriedTransparently() async throws {
        var faults = FakeACMEServer.Faults()
        faults.badNonceOnNewOrder = 2
        let (client, server, responder) = try Self.make(faults: faults)
        _ = try await client.register(termsOfServiceAgreed: true)
        _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
        #expect(server.log.filter { $0 == "POST /order" }.count == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func staleCachedNonceIsRetried() async throws {
        let (client, server, responder) = try Self.make()
        _ = try await client.register(termsOfServiceAgreed: true)
        // The CA forgets every nonce it issued (a restart): the cached one is now bad.
        server.state.withLock { $0.issued.removeAll() }
        _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
        #expect(server.log.filter { $0 == "POST /order" }.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func rateLimitedThrowsWithRetryAfter() async throws {
        var faults = FakeACMEServer.Faults()
        faults.rateLimitNewOrder = 3600
        let (client, _, responder) = try Self.make(faults: faults)
        _ = try await client.register(termsOfServiceAgreed: true)
        do {
            _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
            Issue.record("expected rateLimited")
        } catch let error as ACMEError {
            #expect(error.isRateLimited)
            #expect(error.retryAfter == .seconds(3600))
            #expect(error.problem?.subproblems?.first?.identifier == .dns("a.example"))
        }
        #expect(responder.events.withLock { $0.isEmpty })
    }

    @Test(.timeLimit(.minutes(1)))
    func wrongKeyAuthorizationFailsTheChallengeAndCleansUp() async throws {
        let (client, _, responder) = try Self.make(responder: MemoryResponder(corrupt: true))
        _ = try await client.register(termsOfServiceAgreed: true)
        do {
            _ = try await client.issue(names: ["a.example", "b.example"], certificateKey: .init(), responder: responder)
            Issue.record("expected a failed authorization")
        } catch ACMEError.authorizationFailed(let identifier, let status, let problem) {
            #expect(identifier == .dns("a.example") && status == .invalid)
            #expect(problem?.kind == .incorrectResponse)
        }
        #expect(responder.events.withLock { $0.filter { $0.hasPrefix("cleanUp") }.count } == 2)
        #expect(responder.served.withLock { $0.isEmpty })
    }

    @Test(.timeLimit(.minutes(1)))
    func responderFailureCleansUp() async throws {
        let (client, _, responder) = try Self.make(responder: MemoryResponder(failPresent: true))
        _ = try await client.register(termsOfServiceAgreed: true)
        await #expect {
            _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
        } throws: { error in
            if case .challengeResponder = error as? ACMEError { true } else { false }
        }
        #expect(responder.events.withLock { $0.map { $0.split(separator: " ")[0] } } == ["present", "cleanUp"])
    }

    @Test(.timeLimit(.minutes(1)))
    func externalAccountBinding() async throws {
        let binding = ACMEExternalAccountBinding(keyID: "eab-kid", macKey: Array(SHA256.hash(data: Array("mac".utf8))))
        var faults = FakeACMEServer.Faults()
        faults.externalAccount = binding
        let (client, _, _) = try Self.make(faults: faults)
        await #expect(throws: ACMEError.externalAccountRequired) {
            _ = try await client.register(termsOfServiceAgreed: true)
        }
        await #expect {
            _ = try await client.register(termsOfServiceAgreed: true,
                                          externalAccountBinding: ACMEExternalAccountBinding(keyID: "eab-kid", macKey: [1, 2, 3]))
        } throws: { ($0 as? ACMEError)?.problem?.kind == .unauthorized }
        let account = try await client.register(termsOfServiceAgreed: true, externalAccountBinding: binding)
        #expect(account.status == .valid)
    }

    @Test(.timeLimit(.minutes(1)))
    func transportErrorsAreTyped() async throws {
        struct Down: ACMETransport {
            func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse { throw URLError(.cannotConnectToHost) }
        }
        let client = ACMEClient(directory: .letsEncryptStaging, accountKey: .init(), transport: Down(), options: Self.fast)
        await #expect {
            _ = try await client.register(termsOfServiceAgreed: true)
        } throws: { error in
            if case .transport = error as? ACMEError { true } else { false }
        }
        await #expect {
            _ = try await client.directory()
        } throws: { error in
            if case .transport = error as? ACMEError { true } else { false }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationDuringPollingCleansUp() async throws {
        var faults = FakeACMEServer.Faults()
        faults.pendingPolls = 1_000_000
        var options = Self.fast
        options.maxPollAttempts = .max
        let responder = MemoryResponder()
        let server = try FakeACMEServer(faults: faults, lookup: { responder.lookup($0) })
        let client = ACMEClient(directory: ACMEDirectoryURL("\(FakeACMEServer.base)/directory"), accountKey: .init(),
                                transport: server, options: options)
        _ = try await client.register(termsOfServiceAgreed: true)
        let result = await withTaskGroup(of: (any Error)?.self) { group in
            group.addTask {
                do {
                    _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: responder)
                    return nil
                } catch {
                    return error
                }
            }
            while responder.served.withLock({ $0.isEmpty }) { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(20))
            group.cancelAll()
            return await group.next()!
        }
        #expect(result as? ACMEError == .cancelled)
        #expect(responder.served.withLock { $0.isEmpty })
    }

    @Test func signedRequestsCarryJOSEHeaders() throws {
        let key = P256.Signing.PrivateKey()
        let client = ACMEClient(directory: .letsEncrypt, accountKey: key, transport: try FakeACMEServer(lookup: { _ in nil }))
        let request = try client.httpRequest(for: .init(purpose: .certificate, method: .post, url: "https://x/cert/1",
                                                        nonce: "n", signer: .kid("https://x/acct/1"), accept: "application/pem-certificate-chain"))
        #expect(request.headers["Content-Type"] == "application/jose+json")
        #expect(request.headers["Accept"] == "application/pem-certificate-chain")
        #expect(request.headers["User-Agent"] == "PhotonHTTP-ACME/1")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(request.body)) as? [String: String])
        #expect(object["payload"] == "")
        let signature = try #require(Base64URL.decode(object["signature"]!))
        #expect(JWS.verifyES256(signature, signingInput: Array("\(object["protected"]!).".utf8), key: key.publicKey))
        let get = try client.httpRequest(for: .init(purpose: .directory, method: .get, url: "https://x/directory"))
        #expect(get.body.isEmpty && get.headers["Content-Type"] == nil)
    }
}

/// ``URLSessionACMETransport`` against a loopback TLS listener whose chain is anchored in
/// process (the way it will reach Pebble), never the keychain.
@Suite struct URLSessionACMETransportTests {
    @Test(.timeLimit(.minutes(1)))
    func fetchesOverAnchoredTLS() async throws {
        let (key, chain, root) = try Fixtures.issuedChain()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain)
        try await URLSessionTrustTests.withServer(identity: identity) { port in
            let transport = URLSessionACMETransport(anchors: [root], timeout: .seconds(10))
            let response = try await transport.send(ACMEHTTPRequest(method: .get, url: "https://127.0.0.1:\(port)/directory",
                                                                    headers: ["User-Agent": "test"]))
            #expect(response.status == 200)
            #expect(response[header: "content-type"] == "application/json")
            #expect(response.body == Array(#"{"newNonce":""}"#.utf8))

            let untrusted = URLSessionACMETransport(anchors: [], timeout: .seconds(10))
            await #expect(throws: (any Error).self) {
                _ = try await untrusted.send(ACMEHTTPRequest(method: .get, url: "https://127.0.0.1:\(port)/directory"))
            }

            // Anchored to another root: rejected (#0165: OpenSSL on Linux, in process).
            let wrong = URLSessionACMETransport(anchors: [try Fixtures.issuedChain().2], timeout: .seconds(10))
            await #expect(throws: (any Error).self) {
                _ = try await wrong.send(ACMEHTTPRequest(method: .get, url: "https://127.0.0.1:\(port)/directory"))
            }
        }
    }

    @Test func rejectsNonHTTPURLs() async {
        await #expect(throws: ACMEError.transport("bad URL file:///etc/passwd")) {
            _ = try await URLSessionACMETransport().send(ACMEHTTPRequest(method: .get, url: "file:///etc/passwd"))
        }
    }
}
