import HTTPCore
#if canImport(Network) // Network.framework transports: Apple platforms only (Linux: ngtcp2, #0162)
import Dispatch
import Foundation
import Network
import Security
#endif

/// QUIC transport settings shared by ``QUICListener`` (every accepted connection) and
/// ``QUICConnection/connect(host:port:configuration:)`` (issue #0098).
///
/// The flow-control windows bound what the *peer* can make us buffer: at most
/// `initialMaxData` bytes per connection, and at most `maxStreamsBidirectional` +
/// `maxStreamsUnidirectional` peer streams open at once, because stream credit (MAX_STREAMS)
/// is only granted back when a peer stream finishes.
public struct QUICConfiguration: Sendable, Hashable {
    /// ALPN protocols offered (client) or accepted (server). HTTP/3 is `"h3"`.
    public var alpn: [String]
    /// Peer-initiated bidirectional streams that may be open at once. Sent as
    /// `initial_max_streams_bidi`; the adapter raises the cumulative limit by one each time a
    /// peer bidirectional stream finishes (Network.framework does not, spike gotcha 5).
    public var maxStreamsBidirectional: Int
    /// Peer-initiated unidirectional streams that may be open at once (`initial_max_streams_uni`),
    /// replenished the same way. HTTP/3 needs at least 3.
    public var maxStreamsUnidirectional: Int
    /// Connection-wide receive window (`initial_max_data`).
    public var initialMaxData: Int
    /// Receive window of each peer-opened bidirectional stream
    /// (`initial_max_stream_data_bidi_remote`).
    public var initialMaxStreamDataBidirectionalRemote: Int
    /// Receive window of each locally opened bidirectional stream
    /// (`initial_max_stream_data_bidi_local`).
    public var initialMaxStreamDataBidirectionalLocal: Int
    /// Receive window of each peer-opened unidirectional stream
    /// (`initial_max_stream_data_uni`).
    public var initialMaxStreamDataUnidirectional: Int
    /// Idle timeout in milliseconds (`max_idle_timeout`).
    public var idleTimeoutMilliseconds: Int
    /// The most bytes one `send` hands to Network.framework before waiting for its completion.
    ///
    /// Network.framework accepts about 2–6 MiB per stream beyond the peer's flow-control window
    /// before send completions stall (spike Q7), and that buffer is not configurable. A larger
    /// `send` is split into chunks of this size and each chunk waits for `.contentProcessed`,
    /// so the adapter itself never holds more than one chunk per stream beyond what
    /// Network.framework has accepted.
    public var sendChunkSize: Int
    /// The most peer streams held per connection that ``QUICConnection/inboundStreams`` has not
    /// yet taken (still opening, or ready and waiting). A stream beyond it is reset with
    /// ``rejectedStreamErrorCode``. `nil` means the stream limits plus 2 (Network.framework
    /// clients open one implicit stream that never becomes ready, spike gotcha 8).
    public var pendingStreamLimit: Int?
    /// RESET_STREAM / STOP_SENDING code for streams refused because the pending queue is full
    /// (default `H3_REQUEST_REJECTED`, 0x10b).
    public var rejectedStreamErrorCode: UInt64
    /// Engine threads per listener for the ngtcp2 transport (Linux), each with its own UDP
    /// socket on the port (`SO_REUSEPORT`) and its own connections (#0186). 0, the default
    /// (#0212), means one per core: as many as the event loops. At most 255. Network.framework
    /// (macOS) ignores it. macOS's ngtcp2 transport shares the port through per-client connected
    /// sockets (#0214) and packs clients onto few engines (``packEngines``, #0217).
    public var engineThreads: Int
    /// ngtcp2 (#0213): acknowledge every ack-eliciting packet in the next packet the
    /// connection sends, so the acknowledgement rides in the response that the same engine pass
    /// writes. Default true. False restores ngtcp2's default: acknowledge every second packet,
    /// or after `smoothed RTT / 8`, which on its own usually costs an ACK-only packet per
    /// request. Network.framework ignores it.
    public var immediateAcknowledgements: Bool
    /// ngtcp2 on macOS (#0217): give new client paths to as few engines as the load needs. The
    /// engine that takes new paths keeps them while it is less than 75% busy, then passes the
    /// turn to the next engine, so a lightly loaded server runs on one or two engines and does
    /// not pay every engine's sleep and wake-up per request. Default true. False spreads paths
    /// over every engine by a hash of the client address (#0214). Linux ignores it (the
    /// kernel's `SO_REUSEPORT` hash places datagrams there).
    public var packEngines: Bool
    /// ngtcp2 on macOS (#0221): keep a client path's connected UDP socket (#0214) after its last
    /// connection ended, disconnected, and connect it to the next new path instead of opening
    /// one (at most 32 per engine). Default true. False closes each one (#0219's disconnect,
    /// read, close). Closing sockets on several engines at once made the kernel drop about 1 in
    /// 100,000 new clients' first Initial (a 1 s handshake stall), and opening and closing one
    /// per connection took about half the new-connection rate. Linux ignores it (no path
    /// sockets there).
    public var reusePathSockets: Bool
    /// ngtcp2 on macOS with ``packEngines`` (#0222): an engine takes new client paths while its
    /// busy share averaged over the last few milliseconds, instead of the last one, is below 75%.
    /// A QUIC handshake is a few hundred µs of work, so a few of them make a 1 ms window look
    /// busy and new paths spill onto the next engine; averaged, short connections pack onto
    /// fewer, busier engines. Measured on an M4 Pro (12 engines, `sws-bench h3load
    /// --new-connection`): 13–24% less server CPU per new connection (about nginx's), at 30%
    /// (c=16) and 10% (c=64) lower new-connection rate under a closed-loop load (each client
    /// waits a little longer for its handshake). Default true (#0225; false before): with it
    /// Photon serves 1.5–2.5× nginx's new-connection rate at or below nginx's CPU per
    /// connection (resumed: 260 / 297 µs at c=16 / c=64 against nginx's 295–310); false buys
    /// about 40% (c=16) and 10–25% (c=64) more new connections a second for 15–27% more CPU
    /// each. Keep-alive is unchanged either way. Linux ignores it.
    public var packShortConnections: Bool
    /// ngtcp2 on macOS with ``packEngines`` (#0223): how many engines a burst of new client
    /// paths (a client opening many long-lived connections at once) fills before it spreads to
    /// more, each taking up to 64 divided by this many of it, rounded up (at least 16).
    /// Default 3 (#0224, 4 before): 64 keep-alive connections opened at once run on 3
    /// engines, none of them shard 0 when there are more engines. Fewer engines cost less CPU
    /// per request: the engines and the clients' threads then fit on the performance cores.
    /// On an M4 Pro (12 cores, `sws-bench h3load` keep-alive, c=64) 3 engines served about
    /// 140k req/s at 21 µs of server CPU per request, 4 engines 140k at 26 µs, 2 engines 117k
    /// at 17 µs (nginx, one worker: 43k at 23 µs). 1...255. Linux ignores it.
    public var burstEngines: Int
    /// The default ``burstEngines``.
    public static let defaultBurstEngines = 3

    public init(
        alpn: [String] = ["h3"],
        maxStreamsBidirectional: Int = 100,
        maxStreamsUnidirectional: Int = 8,
        initialMaxData: Int = 4 << 20,
        initialMaxStreamDataBidirectionalRemote: Int = 256 << 10,
        initialMaxStreamDataBidirectionalLocal: Int = 256 << 10,
        initialMaxStreamDataUnidirectional: Int = 64 << 10,
        idleTimeoutMilliseconds: Int = 30_000,
        sendChunkSize: Int = 64 << 10,
        pendingStreamLimit: Int? = nil,
        rejectedStreamErrorCode: UInt64 = 0x10b,
        engineThreads: Int = 0,
        immediateAcknowledgements: Bool = true,
        packEngines: Bool = true,
        reusePathSockets: Bool = true,
        packShortConnections: Bool = true,
        burstEngines: Int = QUICConfiguration.defaultBurstEngines
    ) {
        precondition((1...255).contains(burstEngines), "burstEngines must be 1...255")
        precondition((0...255).contains(engineThreads), "engineThreads must be 0...255")
        precondition(!alpn.isEmpty, "alpn must not be empty")
        precondition(maxStreamsBidirectional >= 0 && maxStreamsUnidirectional >= 0, "stream limits must not be negative")
        precondition(sendChunkSize > 0, "sendChunkSize must be positive")
        if let pendingStreamLimit { precondition(pendingStreamLimit > 0, "pendingStreamLimit must be positive") }
        self.alpn = alpn
        self.maxStreamsBidirectional = maxStreamsBidirectional
        self.maxStreamsUnidirectional = maxStreamsUnidirectional
        self.initialMaxData = initialMaxData
        self.initialMaxStreamDataBidirectionalRemote = initialMaxStreamDataBidirectionalRemote
        self.initialMaxStreamDataBidirectionalLocal = initialMaxStreamDataBidirectionalLocal
        self.initialMaxStreamDataUnidirectional = initialMaxStreamDataUnidirectional
        self.idleTimeoutMilliseconds = idleTimeoutMilliseconds
        self.engineThreads = engineThreads
        self.immediateAcknowledgements = immediateAcknowledgements
        self.packEngines = packEngines
        self.reusePathSockets = reusePathSockets
        self.packShortConnections = packShortConnections
        self.burstEngines = burstEngines
        self.sendChunkSize = sendChunkSize
        self.pendingStreamLimit = pendingStreamLimit
        self.rejectedStreamErrorCode = rejectedStreamErrorCode
    }

    /// The effective pending-stream bound.
    var effectivePendingStreamLimit: Int {
        pendingStreamLimit ?? (maxStreamsBidirectional + maxStreamsUnidirectional + 2)
    }

}

#if canImport(Network)
extension QUICConfiguration {
    /// QUIC options with these transport parameters (bidirectional, the group default).
    func makeOptions() -> NWProtocolQUIC.Options {
        let quic = NWProtocolQUIC.Options(alpn: alpn)
        quic.initialMaxStreamsBidirectional = maxStreamsBidirectional
        quic.initialMaxStreamsUnidirectional = maxStreamsUnidirectional
        quic.initialMaxData = initialMaxData
        quic.initialMaxStreamDataBidirectionalRemote = initialMaxStreamDataBidirectionalRemote
        quic.initialMaxStreamDataBidirectionalLocal = initialMaxStreamDataBidirectionalLocal
        quic.initialMaxStreamDataUnidirectional = initialMaxStreamDataUnidirectional
        quic.idleTimeout = idleTimeoutMilliseconds
        return quic
    }

    /// Options for a locally opened unidirectional stream (`NWConnection(from:using:)`).
    func makeUnidirectionalStreamOptions() -> NWProtocolQUIC.Options {
        let quic = NWProtocolQUIC.Options(alpn: alpn)
        quic.direction = .unidirectional
        return quic
    }
}

/// How a QUIC client checks the server's certificate.
public enum QUICPeerVerification: Sendable, Hashable {
    /// The system's default trust evaluation.
    case system
    /// Accept exactly this leaf certificate (DER), without any trust evaluation. For tests
    /// against the self-signed test identity: no keychain or trust-settings change is needed.
    case pinnedCertificate([UInt8])
}

/// Settings for ``QUICConnection/connect(host:port:configuration:)``.
public struct QUICClientConfiguration: Sendable, Hashable {
    public var quic: QUICConfiguration
    public var peerVerification: QUICPeerVerification
    /// TLS server name (SNI), or `nil` for none.
    public var serverName: String?
    /// How long the handshake may take before `connect` throws ``TransportError/timedOut``.
    public var connectTimeout: Duration

    public init(
        quic: QUICConfiguration = QUICConfiguration(),
        peerVerification: QUICPeerVerification = .system,
        serverName: String? = nil,
        connectTimeout: Duration = .seconds(10)
    ) {
        self.quic = quic
        self.peerVerification = peerVerification
        self.serverName = serverName
        self.connectTimeout = connectTimeout
    }

    func makeParameters() -> NWParameters {
        let quic = self.quic.makeOptions()
        let security = quic.securityProtocolOptions
        if let serverName {
            sec_protocol_options_set_tls_server_name(security, serverName)
        }
        if case .pinnedCertificate(let expected) = peerVerification {
            sec_protocol_options_set_verify_block(security, { _, trust, complete in
                complete(Self.leafCertificate(of: trust) == expected)
            }, DispatchQueue.global())
        }
        let parameters = NWParameters(quic: quic)
        parameters.includePeerToPeer = false
        return parameters
    }

    /// The DER bytes of the peer's leaf certificate. Reads the chain only; no evaluation.
    private static func leafCertificate(of trust: sec_trust_t) -> [UInt8]? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
              let leaf = chain.first
        else { return nil }
        return [UInt8](SecCertificateCopyData(leaf) as Data)
    }
}

extension TransportError {
    /// Maps a Network.framework error on a QUIC stream or connection. Besides the TCP mapping,
    /// the errors seen when the peer closes the connection (`ENETDOWN`, `ECONNREFUSED`,
    /// `EINVAL` on the group, spike gotcha 10) count as ``connectionReset``.
    init(quic error: NWError) {
        if case .posix(let code) = error {
            switch code {
            case .ENETDOWN, .ECONNREFUSED, .EINVAL, .EHOSTDOWN, .ENETUNREACH:
                self = .connectionReset
                return
            default:
                break
            }
        }
        self.init(error)
    }
}

/// `streamApplicationErrorCode` before any reset (UInt64.max) means "no code".
func quicCode(_ value: UInt64) -> UInt64? {
    value == .max ? nil : value
}

extension NWConnection {
    var quicMetadata: NWProtocolQUIC.Metadata? {
        metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
    }
}

extension NWConnectionGroup {
    var quicMetadata: NWProtocolQUIC.Metadata? {
        metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
    }
}
#endif
