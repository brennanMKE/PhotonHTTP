// The ngtcp2 engine's TLS session tickets (#0223): Linux with OpenSSL, macOS with the NGTCP2 trait.
#if HTTP3 && ((os(Linux) && OpenSSL) || NGTCP2)
import CNGTCP2
import HTTPTestSupport
@testable import NetworkTransport
import Testing

/// Every engine's TLS context of one identity encrypts its session tickets with the identity's
/// key (#0223), so a client resumes on whichever engine its next connection lands; a new
/// identity (a reload) has a new key, and its contexts refuse the old tickets.
@Suite struct NGTCP2SessionTicketTests {
    @Test func aTicketResumesOnAnotherContextWithTheSameKeyOnly() throws {
        let material = try TestIdentity.load()
        let result = material.pkcs12.withUnsafeBufferPointer {
            photon_quic_ticket_selftest($0.baseAddress, $0.count, TestIdentity.password)
        }
        // 1: no ticket from the first handshake; 2: not resumed on the second context;
        // 4: resumed on the context with another key.
        #expect(result == 0)
    }

    @Test func eachIdentityHasItsOwnTicketKey() throws {
        let material = try TestIdentity.load()
        let first = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        let reloaded = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        #expect(first.sessionTicketKey.count == Int(PHOTON_QUIC_TICKET_KEY_LENGTH))
        #expect(first.sessionTicketKey != reloaded.sessionTicketKey)
        let copy = first
        #expect(copy.sessionTicketKey == first.sessionTicketKey)
    }
}
#endif
