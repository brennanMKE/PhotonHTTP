# Third-party code in PhotonHTTP

PhotonHTTP is MIT-licensed and has no Swift package dependencies. Linux builds include the
following code, all under permissive (non-copyleft) licenses:

| Component | Version | License | Where | Used for |
|---|---|---|---|---|
| [ngtcp2](https://github.com/ngtcp2/ngtcp2) | see `Sources/CNGTCP2/VERSION` | MIT (`Sources/CNGTCP2/LICENSE`) | Vendored unchanged in `Sources/CNGTCP2/vendor` by `scripts/linux/vendor-ngtcp2.sh`; compiled on Linux only | QUIC transport for HTTP/3 on Linux |
| [OpenSSL](https://www.openssl.org) | 3.5 (`scripts/linux/build-openssl.sh`) | Apache-2.0 | Not in the repository. Built from the release tarball (SHA-256 checked) and linked statically into Ubuntu builds; native Linux builds may link the system's OpenSSL 3 | TLS for HTTPS and QUIC on Linux |

Binaries that link OpenSSL statically must carry its license text (`LICENSE.txt`, which
`build-openssl.sh` copies next to the libraries) when they are distributed.

macOS builds use only Apple's system frameworks.
