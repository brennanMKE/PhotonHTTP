// PhotonHTTP's glue over ngtcp2 for the Linux QUIC transport (M19 #0162). Not vendored code:
// it lives beside the vendored ngtcp2 and is kept by scripts/linux/vendor-ngtcp2.sh.
//
// What is easier in C than in Swift: the crypto callbacks ngtcp2_crypto_ossl provides, the
// ngtcp2_crypto_conn_ref an SSL must carry, connection-ID and stateless-reset-token
// generation, a TLS 1.3 SSL_CTX for QUIC made from an HTTPS identity's SSL_CTX, and UDP
// receive/send with the packet-info control messages (the local address each datagram arrived
// on, and the source address of each reply), which a server bound to `::` or `0.0.0.0` needs.
#ifndef PHOTON_QUIC_H
#define PHOTON_QUIC_H

#include <stddef.h>
#include <stdint.h>

// Declared on Linux whenever OpenSSL's headers are present, and on macOS when the NGTCP2 trait
// puts Homebrew's OpenSSL on the include path (#0186); with OpenSSL older than 3.5 (no QUIC
// TLS API) the functions are stubs and photon_quic_global_init fails, so the server reports
// that HTTP/3 needs OpenSSL 3.5 instead of failing to build.
#if (defined(__linux__) || defined(__APPLE__)) && __has_include(<openssl/ssl.h>)
#define PHOTON_QUIC_AVAILABLE 1
#include <sys/socket.h>
#include <sys/types.h>
#include <openssl/ssl.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>

/// Server transport parameters (RFC 9000 §18.2), from QUICConfiguration.
typedef struct {
    uint64_t max_streams_bidi;
    uint64_t max_streams_uni;
    uint64_t max_data;
    uint64_t max_stream_data_bidi_local;
    uint64_t max_stream_data_bidi_remote;
    uint64_t max_stream_data_uni;
    uint64_t idle_timeout_ns;
    /// Ack-eliciting packets received before an immediate acknowledgement (ngtcp2's
    /// `ack_thresh`; 0 keeps ngtcp2's default, 2). #0213.
    uint64_t ack_threshold;
} photon_quic_params;

typedef struct photon_quic_conn photon_quic_conn;

/// Once per process (ngtcp2_crypto_ossl_init). Returns 0 on success.
int photon_quic_global_init(void);

/// Compares PhotonHTTP's HKDF (#0220) with ngtcp2's own over random inputs, SHA-256 and SHA-384:
/// the number of mismatches, or -1 if the fast path is unavailable. Tests only.
int photon_quic_hkdf_selftest(void);

/// Monotonic nanoseconds, ngtcp2's clock.
ngtcp2_tstamp photon_quic_now(void);

/// A TLS 1.3-only server SSL_CTX for QUIC with the certificate, key and chain of `identity`
/// (an HTTPS SSL_CTX) and its own ALPN list (wire format, copied): the server's order wins.
/// `ticket_key` (PHOTON_QUIC_TICKET_KEY_LENGTH bytes, or NULL for OpenSSL's random key per
/// context) encrypts its TLS session tickets (#0223): every engine's context of one identity
/// gets the same key, so a ticket resumes on any engine. NULL on failure. Free with
/// photon_quic_ssl_ctx_free.
SSL_CTX *photon_quic_ssl_ctx_new(SSL_CTX *identity, const unsigned char *alpn, unsigned int alpn_length,
                                 const uint8_t *ticket_key, size_t ticket_key_length);
/// Session ticket key length: a 16-byte key name, a 32-byte HMAC key and a 32-byte AES key.
#define PHOTON_QUIC_TICKET_KEY_LENGTH 80
/// Checks session tickets across server contexts (#0223) with in-memory TLS 1.3 handshakes:
/// a ticket from one context made from the PKCS#12 identity resumes on a second context with
/// the same key and not on one with another key. 0 if so; otherwise a bit per failed step
/// (1 the first handshake or its ticket, 2 the resumption, 4 the other key); -1 if the
/// identity or a context cannot be made.
int photon_quic_ticket_selftest(const uint8_t *pkcs12, size_t length, const char *password);
void photon_quic_ssl_ctx_free(SSL_CTX *ctx);
/// An identity SSL_CTX (certificate, key and intermediates) from PKCS#12 bytes, for
/// photon_quic_ssl_ctx_new where the identity is not an OpenSSL one (macOS, #0186). NULL if
/// the bytes or the password are wrong. Free with photon_quic_identity_free.
SSL_CTX *photon_quic_identity_from_pkcs12(const uint8_t *bytes, size_t length, const char *password);
void photon_quic_identity_free(SSL_CTX *ctx);

/// A server connection for the client Initial `hd` (from ngtcp2_accept) on `path`. `app` holds
/// the application callbacks; the crypto and rand callbacks are filled in here, and
/// get_new_connection_id too unless `app` sets it. The server's first connection ID starts
/// with `shard`, the engine that owns the connection (#0186).
/// `user_data` is passed to every callback. NULL on failure (`*error` is an ngtcp2 or -1 code).
photon_quic_conn *photon_quic_server_new(SSL_CTX *ctx, const ngtcp2_pkt_hd *hd, const ngtcp2_path *path,
                                         const ngtcp2_callbacks *app, const photon_quic_params *params,
                                         uint8_t shard, void *user_data, int *error);
/// Fills `cid` with `cidlen` random bytes, the first set to `shard` (the owning engine, so a
/// datagram that reaches another engine can be forwarded, #0186), and `token` with its
/// stateless reset token, for an app's get_new_connection_id callback (which then routes the
/// new ID). 0 on success.
int photon_quic_fill_connection_id(ngtcp2_cid *cid, uint8_t *token, size_t cidlen, uint8_t shard);

/// A TLS 1.3-only client SSL_CTX for QUIC that does not verify the server's certificate: for
/// the `sws-bench h3load` load client on loopback (#0218), never for a real client. `groups`
/// (OpenSSL's list syntax, e.g. "X25519") replaces the default key-exchange groups unless NULL.
/// NULL on failure. Free with photon_quic_client_ssl_ctx_free.
SSL_CTX *photon_quic_insecure_client_ssl_ctx_new(const char *groups);
/// Makes `ctx` (from photon_quic_insecure_client_ssl_ctx_new) keep the newest session ticket
/// its connections receive and offer it on each new connection (#0223: `h3load --resume`).
/// One store per context: use a context from one thread only. 0 on success.
int photon_quic_client_enable_resumption(SSL_CTX *ctx);
void photon_quic_client_ssl_ctx_free(SSL_CTX *ctx);
/// 1 if the connection's TLS handshake resumed a session, else 0.
int photon_quic_conn_resumed(photon_quic_conn *conn);

/// Client transport parameters and settings for photon_quic_client_new (#0218).
typedef struct {
    uint64_t max_streams_bidi;
    uint64_t max_streams_uni;
    uint64_t max_data;
    uint64_t max_stream_data_bidi_local;
    uint64_t max_stream_data_uni;
    uint64_t idle_timeout_ns;
    uint64_t handshake_timeout_ns;
} photon_quic_client_params;

/// A client connection on `path` (a connected UDP socket's addresses) with random connection
/// IDs, ALPN `alpn` (wire format) and SNI `server_name` (may be NULL). Crypto, rand and
/// connection-ID callbacks are filled in as for photon_quic_server_new. NULL on failure
/// (`*error` is an ngtcp2 or -1 code). Free with photon_quic_conn_free. #0218.
photon_quic_conn *photon_quic_client_new(SSL_CTX *ctx, const ngtcp2_path *path, const ngtcp2_callbacks *app,
                                         const photon_quic_client_params *params, const char *server_name,
                                         const unsigned char *alpn, unsigned int alpn_length,
                                         void *user_data, int *error);

/// Writes a client's Initial datagram that carries only PING and PADDING (1200 bytes), for
/// `dcid` and `scid`, protected with the client's Initial keys: what OpenSSL's QUIC client
/// sends as its probe when its first flight got no answer (#0237). For tests. The length, or -1.
ngtcp2_ssize photon_quic_write_client_probe_initial(uint8_t *dest, size_t destlen, uint32_t version,
                                                    const ngtcp2_cid *dcid, const ngtcp2_cid *scid,
                                                    int64_t pkt_num);

ngtcp2_conn *photon_quic_conn_get(photon_quic_conn *conn);
SSL *photon_quic_conn_ssl(photon_quic_conn *conn);
void photon_quic_conn_free(photon_quic_conn *conn);

/// The ALPN protocol the handshake selected, or length 0.
void photon_quic_conn_alpn(photon_quic_conn *conn, const unsigned char **data, unsigned int *length);

/// ngtcp2's versioned-ABI calls are C macros, which Swift cannot import: plain wrappers.
static inline int photon_conn_read_pkt(ngtcp2_conn *conn, const ngtcp2_path *path, const ngtcp2_pkt_info *pi,
                                       const uint8_t *pkt, size_t pktlen, ngtcp2_tstamp ts) {
    return ngtcp2_conn_read_pkt(conn, path, pi, pkt, pktlen, ts);
}
static inline ngtcp2_ssize photon_conn_writev_stream(ngtcp2_conn *conn, ngtcp2_path *path, ngtcp2_pkt_info *pi,
                                                     uint8_t *dest, size_t destlen, ngtcp2_ssize *pdatalen,
                                                     uint32_t flags, int64_t stream_id, const ngtcp2_vec *datav,
                                                     size_t datavcnt, ngtcp2_tstamp ts) {
    return ngtcp2_conn_writev_stream(conn, path, pi, dest, destlen, pdatalen, flags, stream_id, datav, datavcnt, ts);
}
static inline ngtcp2_ssize photon_conn_write_connection_close(ngtcp2_conn *conn, ngtcp2_path *path, ngtcp2_pkt_info *pi,
                                                              uint8_t *dest, size_t destlen, const ngtcp2_ccerr *ccerr,
                                                              ngtcp2_tstamp ts) {
    return ngtcp2_conn_write_connection_close(conn, path, pi, dest, destlen, ccerr, ts);
}

/// Ends a flush (#0222): sets the pacing timer for the packets just written
/// (`ngtcp2_conn_update_pkt_tx_time`) and returns the connection's next expiry. The pacing timer
/// counts only when it held packets back (this flush started before it passed) or
/// `held_back` (a stream still had data to write when the flush stopped): after a flush that
/// wrote everything, nothing waits for it, and waking the engine for it (about 3 times per
/// short connection, each under 100 µs ahead) only costs a pass.
ngtcp2_tstamp photon_conn_flushed(ngtcp2_conn *conn, ngtcp2_tstamp ts, int held_back);

/// Asks the kernel for each datagram's destination address (IP_PKTINFO / IPV6_RECVPKTINFO).
int photon_udp_enable_pktinfo(int fd, int family);

/// Receives one datagram. `local` gets the address it was sent to (port `local_port`), or the
/// socket's bound address when the kernel gave none. Returns its length, or -1 (errno).
ssize_t photon_udp_recv(int fd, uint8_t *buffer, size_t length,
                        struct sockaddr_storage *remote, socklen_t *remote_length,
                        struct sockaddr_storage *local, socklen_t *local_length, uint16_t local_port);

/// Sends one datagram to `remote` from `local`'s address. Returns bytes sent, or -1 (errno).
ssize_t photon_udp_send(int fd, const uint8_t *buffer, size_t length,
                        const struct sockaddr *remote, socklen_t remote_length,
                        const struct sockaddr *local, socklen_t local_length);

#if defined(__APPLE__)
/// macOS (#0214): a non-blocking UDP socket bound to `local` (with SO_REUSEPORT, next to the
/// listener) and connected to `remote`, so the kernel delivers that peer's datagrams to it
/// instead of the listener. IPv4-mapped addresses use an AF_INET socket. -1 on failure (errno).
int photon_udp_connected_socket(const struct sockaddr *local, socklen_t local_length,
                                const struct sockaddr *remote, socklen_t remote_length);

/// Connects a disconnected socket from photon_udp_connected_socket (still bound to the
/// listener's port) to `remote`, reusing it for another client path (#0221). Clears an error
/// its last peer left. 0 on success; -1 when it is not connected (errno: EAFNOSUPPORT, its
/// family differs; EADDRINUSE, another socket holds the path; others); -2 when it is connected
/// from another local address than `local` (it must then be disconnected and closed).
int photon_udp_reconnect(int fd, const struct sockaddr *local, socklen_t local_length,
                         const struct sockaddr *remote, socklen_t remote_length);

/// Turns the destination address of each datagram (IP_PKTINFO / IPV6_RECVPKTINFO) on or off
/// for a socket from photon_udp_connected_socket (#0230): on while it is disconnected and
/// receives for every sender, off once it is connected again and its client's first datagram
/// arrived (#0235). 0, or -1 (errno).
int photon_udp_set_pktinfo(int fd, int on);

/// Receives one datagram on a socket from photon_udp_connected_socket. `*from_length` is 0 when
/// it came from `peer`; otherwise `from` holds its real source (in `peer`'s family): a datagram
/// queued between the socket's bind() and connect(), or while it was disconnected, when it
/// received for every sender. Then `to` holds the address it was sent to (in `peer`'s family,
/// port `local_port`) when the kernel gave one (photon_udp_set_pktinfo), else `*to_length` is 0.
ssize_t photon_udp_recv_connected(int fd, uint8_t *buffer, size_t length, const struct sockaddr_storage *peer,
                                  struct sockaddr_storage *from, socklen_t *from_length,
                                  struct sockaddr_storage *to, socklen_t *to_length, uint16_t local_port);
#endif

/// Whether two socket addresses have the same family, address and port.
int photon_sockaddr_equal(const struct sockaddr *a, const struct sockaddr *b);
#endif

#endif
