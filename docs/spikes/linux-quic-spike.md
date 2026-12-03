# Linux QUIC spike (#0161, M19 phase 3)

Which QUIC library should carry HTTP/3 on Linux? macOS uses Network.framework's QUIC
([quic-spike.md](quic-spike.md)); Linux has no system QUIC. `HTTP3` and `QPACK` only need a
`MultiplexedTransport` (ROADMAP §5.2), so the library has to provide QUIC streams, not HTTP/3.

**Outcome: GO with ngtcp2 1.26.0 over OpenSSL 3.5's QUIC TLS API**, vendored as C source. The
owner chose it ("Vendor ngtcp2 + OpenSSL 3.5", 2026-12-02), with the constraint that nothing
GPL-licensed may enter the MIT package. The transport is #0162.

## Candidates

| Library | Language / TLS | License | Threading and I/O | Verdict |
|---|---|---|---|---|
| **ngtcp2** | C; OpenSSL 3.5 (`ngtcp2_crypto_ossl`), also BoringSSL, wolfSSL, GnuTLS | MIT | No I/O, no threads: the app owns the UDP socket and the timers | **Chosen.** Pure transport, so our HTTP3/QPACK stay in charge; curl and nghttp2's tools use it |
| MsQuic | C; OpenSSL/schannel | MIT | Own worker threads and datapath | Harder to fit task-group lifetimes and our no-hidden-threads rule |
| quiche | Rust with a C API; BoringSSL | BSD-2 | No I/O, like ngtcp2 | Needs a Rust toolchain and BoringSSL in every build |
| lsquic | C; BoringSSL | MIT | Own event loop and an HTTP/3 layer we would bypass | BoringSSL only; bundled HTTP/3 |

Licenses: ngtcp2 (MIT) and OpenSSL 3 (Apache-2.0) are compatible with PhotonHTTP's MIT license
(see `THIRD_PARTY_LICENSES.md`). ngtcp2's GnuTLS backend (LGPL) is not used; Debian's
`libngtcp2-crypto-gnutls` package is why ngtcp2 is vendored rather than taken from the
distribution, together with Debian 13 and Ubuntu 24.04 shipping ngtcp2 1.11 without the OpenSSL
backend.

## How it is packaged

- `scripts/linux/vendor-ngtcp2.sh [tag]` copies ngtcp2's library and the shared + OpenSSL crypto
  sources into `Sources/CNGTCP2/vendor` and writes `Sources/CNGTCP2/wrappers/*.c`, which compile
  them only on Linux with OpenSSL headers present (the crypto backend only with OpenSSL ≥ 3.5).
  On macOS the target is empty.
- OpenSSL 3.5 is needed for its QUIC TLS API. Debian 13 ships 3.5. For Ubuntu 24.04 (OpenSSL
  3.0), `scripts/linux/build-ubuntu.sh` builds OpenSSL 3.5.10 from source
  (`build-openssl.sh`) and links it statically without exporting its symbols, so the system
  libcurl (FoundationNetworking, used by the ACME client) keeps its own OpenSSL 3.0.
- With OpenSSL older than 3.5 everything still builds; `QUICListener.isAvailable` is false and
  `http3` fails at startup with a message.

## What was verified (yoyo, Raspberry Pi 5, Debian 13, OpenSSL 3.5.7)

- Handshake with ALPN `h3` from `curl --http3-only` (OpenSSL's QUIC client) and aioquic 1.9.2.
- Bidirectional request streams and the three unidirectional HTTP/3 streams each way, FIN both
  ways, application error codes in CONNECTION_CLOSE (`H3_NO_ERROR` on graceful close).
- Flow control as back-pressure: receive credit is returned only as the reader consumes;
  6 × 20 MB in parallel under about 750 dropped datagrams, all byte-identical.
- 1,000 requests at 100 and at 200 concurrent connections (aioquic): all 200.
- In production on swift.sstools.co (Ubuntu 24.04 x86_64, Let's Encrypt) over the internet.

Not verified in isolation: RESET_STREAM / STOP_SENDING codes on the wire (the mapping matches
the NW transport and is exercised by HTTP3's own tests over in-memory transports, but no Linux
QUIC client test drives it); see #0172.
