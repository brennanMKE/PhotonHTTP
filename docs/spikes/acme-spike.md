# ACME spike (#0147, M18 item 18.2)

Can the server turn a key it generated and a PEM chain from an ACME CA into a TLS identity, with CryptoKit, CommonCrypto and Security.framework only (no openssl at runtime, no packages, no keychain)? And are CSR, JWS and outbound HTTPS feasible with the same constraints?

**Verdict: GO.** Every question has a working, tested answer. The code is the new `ACME` library target (`Sources/ACME/`), which #0149–#0151 build on. The tests are in `Tests/ACMETests/`.

## Environment

| | |
|---|---|
| OS | macOS 27.0 (26A428), arm64 |
| Toolchain | Swift 6.4.2 (swiftlang-6.4.2.1.9), Command Line Tools SDK; package deployment target macOS 15 |
| Cross-check tools (tests only) | Homebrew OpenSSL 4.1.0; `/usr/bin/openssl` is LibreSSL 3.3.6 and is used only if Homebrew's is missing |
| Network | loopback only, port 0; no external host was contacted |

## How to run

```bash
swift build -j 2
scripts/guarded.sh -t 600 -- swift test -j 2 --filter ACMETests   # 42 tests, about 0.4 s
```

The layout matrix and the cost figures below are printed by `PKCS12Tests/layoutMatrix` and `InMemoryIdentityCostTests/buildCost`.

## Results

| # | Question | Result | Evidence |
|---|---|---|---|
| 1 | PKCS#12 written in Swift accepted by `SecPKCS12Import` + `kSecImportToMemoryOnly` | **Works** | P-256 key from CryptoKit, certificate built with our DER code, bundle from `PKCS12.make`, imported with the existing `TLSIdentity(pkcs12:password:)`. A `TCPListener` on 127.0.0.1:0 served it; an `NWConnection` client read the presented chain with `sec_protocol_metadata_access_peer_certificate_chain` and got exactly our leaf (and intermediate). Tests: `InMemoryIdentityHandshakeTests`. openssl decrypts our bundles and recovers the same PKCS#8 key and certificates (`opensslReadsOurBundle`), and our App. B KDF reproduces the MAC of an openssl `-legacy` bundle (`kdfMatchesOpenSSLMac`). See table 1 for the layouts. |
| 1b | RSA-2048 | **Works** | openssl generated the RSA key and certificate (the ACME target has no RSA code). `PKCS12.make(privateKeyPKCS8:)` wrapped them in the legacy and modern layouts, and both handshook (`rsa2048ViaPKCS12`). |
| 2 | Another keychain-free path to `sec_identity_t` | **Works: `SecIdentityCreate` is public** | The macOS 27 SDK declares `SecIdentityCreate(allocator, certificate, privateKey)` in the public `Security/SecIdentity.h`, `API_AVAILABLE(macos(10.12))`, and Swift imports it. `SecKeyCreateWithData` (ANSI X9.63 `04‖X‖Y‖D` = CryptoKit's `x963Representation`) gives an in-memory `SecKey`, and `SecIdentityCreate` pairs it with a `SecCertificate`. It returns nil for a key that does not match the certificate (`directRejectsAMismatchedKey`). The identity handshakes with leaf + intermediate (`directSecIdentityCreate`). It costs 26 µs against 4–11 ms for the PKCS#12 route. No keychain API is involved. `SecIdentityCreateWithCertificate` (keychain search) and `SecItemAdd` were not tried, as required. |
| 3 | DER for CSR with SAN, SEC1/PKCS#8, PEM chains, `notAfter` | **Works** | `DER` (writer) and `DERReader`/`DERNode` (reader), about 250 lines. The CSR passes `openssl req -verify -noout -text` with `verify OK`, SAN `DNS:example.com, DNS:www.example.com, IP Address:192.0.2.7`, `Subject: CN=example.com` and `ecdsa-with-SHA256` (`csrVerifiesWithOpenSSL`). Our PKCS#8 and SubjectPublicKeyInfo are byte-identical to CryptoKit's `derRepresentation` over 20 random keys. Our SEC1 key passes `openssl ec -check`. Our self-signed and root→intermediate→leaf certificates pass `openssl verify -purpose sslserver`. `CertificateInfo` reads `notAfter` from our certificates and from openssl's test identity, and agrees with `openssl x509 -enddate`. `PEM.certificates(in:)` splits chains with CRLF line endings and text between blocks. |
| 4 | JWS ES256 (raw r‖s), RFC 7638 thumbprint | **Works** | RFC 7515 A.3: the published signature `DtEhU3lj…6NU1Q` verifies with the published `x`/`y`, a tampered input fails, and our own signatures are 64 bytes and verify. RFC 7638 §3.1: the thumbprint is `NzbLsXh8uDCcd-6MNwXF4W_7noWXFZAfHkxZsRGC9Xs`. The flattened JWS (`jwk` and `kid` forms, POST-as-GET with an empty payload) round-trips through `JSONSerialization` and verifies (`JWSTests`). |
| 5 | Outbound HTTPS to the ACME directory; trusting Pebble's CA in process only | **Works with `URLSession`** | `AnchoredTrustDelegate` answers `NSURLAuthenticationMethodServerTrust` with `SecTrustSetAnchorCertificates` + `SecTrustSetAnchorCertificatesOnly(true)` + `SecTrustEvaluateWithError`, then `URLCredential(trust:)`. Against a loopback listener whose leaf chains to a test root, it accepts the request when anchored to that root. It rejects with no anchors (system trust) and when anchored to a different root (`URLSessionTrustTests`). The session is ephemeral, with `urlCredentialStorage`, cookies and cache set to nil, so nothing persists and nothing touches the keychain. |

### Table 1: PKCS#12 layouts and `SecPKCS12Import` (memory only)

Our writer can protect the key bag and the cert bags in three ways each: none, `pbeWithSHAAnd3-KeyTripleDES-CBC` (RFC 7292 App. B KDF, SHA-1), and PBES2 (PBKDF2-HMAC-SHA256, AES-256-CBC, UTF-8 password). The MAC can be none, HMAC-SHA1 or HMAC-SHA256 (App. B KDF with the matching hash). Iterations were 2048. All 27 combinations:

| Key bag | Cert bags | MAC | Result |
|---|---|---|---|
| any | any | none | `errSecDecode` (-26275) |
| plain `keyBag` | any | SHA-1 or SHA-256 | Import succeeds but returns **no identity** (certificates only). openssl reads the same bundle and recovers the key (`opensslReadsAPlainKeyBag`), so the bag is well formed and Security.framework ignores it. |
| `pkcs8ShroudedKeyBag`, 3DES or PBES2/AES-256 | none, 3DES or PBES2/AES-256 | SHA-1 or SHA-256 | **Accepted** (all 16) |

So Security.framework requires a MAC and a shrouded key bag. Certificate encryption is optional. The simplest accepted layout is a shrouded key (3DES or AES), plain certificate bags and an HMAC-SHA1 MAC. The OpenSSL 3+ default bundle (PBES2/AES-256, HMAC-SHA256) also imports on macOS 27 (`opensslDefaultBundleImports`). That contradicts the old note in `scripts/make-test-identity.sh`, but older macOS releases were not tested.

**Exact layout of the default (`PKCS12.Layout.legacy`)**, the same as `openssl pkcs12 -export -legacy`:

```
PFX SEQUENCE {
  version INTEGER 3
  authSafe ContentInfo { id-data, [0] OCTET STRING {         -- DER of AuthenticatedSafe
    AuthenticatedSafe SEQUENCE {
      ContentInfo { id-encryptedData, [0] EncryptedData {
        version 0,
        EncryptedContentInfo { id-data,
          AlgorithmIdentifier { pbeWithSHAAnd3-KeyTripleDES-CBC, { salt OCTET STRING(8), iterations 2048 } },
          [0] IMPLICIT ciphertext of SafeContents {
            SafeBag { certBag, [0] CertBag { x509Certificate, [0] OCTET STRING leafDER },
                      attributes SET { localKeyID = SHA-1(leafDER) [, friendlyName BMPString] } }
            SafeBag { certBag, [0] CertBag { x509Certificate, [0] OCTET STRING intermediateDER } }   -- per intermediate
          } } } }
      ContentInfo { id-data, [0] OCTET STRING { SafeContents {
        SafeBag { pkcs8ShroudedKeyBag, [0] EncryptedPrivateKeyInfo {
                    { pbeWithSHAAnd3-KeyTripleDES-CBC, { salt(8), 2048 } }, OCTET STRING ciphertext(PKCS#8) },
                  attributes SET { localKeyID = SHA-1(leafDER) } }
      } } }
    } } }
  macData { DigestInfo { { sha1, NULL }, OCTET STRING HMAC-SHA1 }, macSalt OCTET STRING(8), iterations 2048 }
}
```

Key: App. B KDF ID 1, 24 bytes. IV: ID 2, 8 bytes. MAC key: ID 3, 20 bytes. The password is BMPString (UTF-16BE) plus a two-byte zero terminator. The MAC covers the content octets of the authSafe OCTET STRING. 3DES-CBC and AES-CBC use `CCCrypt` with PKCS#7 padding. PBKDF2 uses `CCKeyDerivationPBKDF`. SHA-1, SHA-256 and HMAC come from CryptoKit.

### Cost

Medians of 15 runs, debug build, P-256, leaf + intermediate:

| Step | Time |
|---|---|
| `PKCS12.make` (legacy, 2048 iterations ×3 KDF runs + MAC) | 8.0 ms |
| `InMemoryIdentity.viaPKCS12`, legacy (write + `SecPKCS12Import`) | 10.9 ms |
| `InMemoryIdentity.viaPKCS12`, modern (PBES2/AES-256) | 4.1 ms |
| `InMemoryIdentity.direct` (`SecKeyCreateWithData` + `SecIdentityCreate`) | 0.026 ms |
| `CSR.make` | 0.15 ms |

All of these run once per issuance or renewal, so none of them matters for performance.

## Finding outside the spike's questions: intermediates were never sent

Before this change, `TLSIdentity(pkcs12:)` called `sec_identity_create(identity)`, which presents **the leaf alone**, even when the `.p12` holds the full chain. A Let's Encrypt `fullchain.pem` converted per docs/guide/tls.md (the certbot path of #0146) would have served no intermediate, and clients that do not fetch AIA (curl, most non-browser clients) fail verification.

The fix is in this branch. `TLSIdentity(pkcs12:)` now reads `kSecImportItemCertChain`, drops the leaf and any self-issued root, and builds the Network.framework identity with `sec_identity_create_with_certificates(identity, intermediates)`. That call takes the intermediates **without** the leaf; the handshake then presents leaf + intermediates. The new `TLSIdentity(secIdentity:intermediates:)` takes DER intermediates explicitly. Tests: `pkcs12ImportPresentsIntermediatesButNotTheRoot` (our bundle with leaf + intermediate + root presents leaf + intermediate) and `opensslFullchainBundlePresentsTheIntermediate` (an openssl `-legacy` bundle). The self-signed test identity is unaffected, since its chain is the leaf alone.

## Recommendations

**#0149 (ACME client)**

- Reuse `JWS.sign(payload:url:nonce:keyIdentifier:key:)` (flattened JSON, `jwk`/`kid`, POST-as-GET with `payload: nil`), `JWK`, `JWS.keyAuthorization`, `CSR.make(key:names:)` (base64url it with `Base64URL.encode` for `finalize`), `PEM.certificates(in:)` for the downloaded chain, and `CertificateInfo` for `notAfter`/SANs.
- Use `URLSession` for outbound HTTPS. The reverse proxy's upstream client (#0120) speaks plaintext HTTP/1.1 only, and ACME needs TLS, redirects and `Retry-After`, none of which are on the hot path, so Foundation is fine here. Configure it with `AnchoredTrustDelegate.ephemeralConfiguration()` and `AnchoredTrustDelegate(anchors:)`: Pebble's CA from #0148 in tests, and empty anchors (system trust) for Let's Encrypt. Keep the delegate the only trust decision. Never add a CA to trust settings.
- Account keys are P-256 (`P256.Signing.PrivateKey`). Persist them with CryptoKit's `pemRepresentation` (PKCS#8). `ECKeyEncoding.sec1/pkcs8` match CryptoKit's encoders if a SEC1 file is ever wanted.

**#0151 (certificate manager)**

- Build the identity with `InMemoryIdentity.viaPKCS12(privateKey:chain:)`. Its layout is `.legacy`, the one every macOS release handles, and its password is random and lives only in memory. Hand the result to `TLSIdentityStore.replace(with:)`, as `inMemoryIdentitySwapsIntoTheStore` does. Nothing is written to disk except the PEM key and chain.
- `InMemoryIdentity.direct` (`SecIdentityCreate`) is 400× cheaper and needs no PKCS#12. It is a good fallback, or the primary path if `SecIdentityCreate` stays public. It was only verified on macOS 27 with the macOS 27 SDK, and its header availability says 10.12. Before choosing it as primary, check that it links and runs on macOS 15, the deployment target.
- Use `CertificateBuilder.make` for the self-signed placeholder served before the first issuance.
- Always pass the intermediates (the `chain` argument does). Verify with a handshake test that reads the presented chain, like `ACMETestSupport.handshake(tls:expectedLeaf:)`.

**#0150** needs nothing from this spike beyond `JWS.keyAuthorization`.

## Gotchas

1. **A plain `keyBag` gives no identity.** `SecPKCS12Import` returns success with certificates only, and `TLSIdentity` reports `noIdentity`. The key must be in a `pkcs8ShroudedKeyBag`.
2. **The MAC is mandatory.** Without `macData`, import fails with `errSecDecode` whatever the bags hold.
3. **`sec_identity_create` drops the chain.** Use `sec_identity_create_with_certificates` with the intermediates only, not the leaf (see the finding above).
4. **Non-ASCII passwords and openssl.** A bundle written by openssl with `-passout pass:pässwörd` (password passed through `Process`) matched neither UTF-16BE nor byte-wise BMP encodings of the password, and Security.framework rejected it with `errSecAuthFailed`. This is probably Unicode normalization of the argument. It does not matter for ACME, because the in-memory password is random base64url (ASCII), but certbot users with non-ASCII `.p12` passwords might hit it.
5. Under the project's `InternalImportsByDefault`, `TLSIdentity.swift` now needs `public import Security`, because `secIdentity` and `init(secIdentity:)` are public.
6. The certificate's `keyUsage` encoding is the DER BIT STRING with the unused-bit count: `03 02 07 80` is digitalSignature, and `03 02 02 84` is keyCertSign + digitalSignature for the CA. openssl `verify -purpose sslserver` checks both, so a wrong count shows up there.

## Porting to Linux (#0164)

All platform crypto in `Sources/ACME` sits behind one seam, `Sources/ACME/ACMECrypto.swift`. The rest of the target compiles without CryptoKit, CommonCrypto or Security: DER, PEM, CSR and certificate structure, X.509 parsing, JWS assembly, base64url, `ACMEOrderFlow`, `ACMEClient`, the manager's storage and renewal timing, `HTTP01ChallengeStore`, `ACMEChallengeMiddleware` and `HTTPSRedirect`. The macOS backend is `AppleACMECrypto.swift`. It uses `CryptoKitConveniences.swift` (the `P256.Signing.PrivateKey` overloads of the public API), `InMemoryIdentity.swift` and `PKCS12.swift`, and each of these files is wrapped in `#if canImport(CryptoKit)` / `canImport(Security)` / `canImport(CommonCrypto)`. `AnchoredTrustDelegate.swift` is wrapped in `#if canImport(Security)`.

An OpenSSL backend is one new file, `#if canImport(COpenSSL)` (or whatever M19 names the module), that provides the following.

1. **`typealias PlatformACMECrypto = <backend>`.** `ACMECrypto.platform` is the default backend of `ACMECertificateManager`. It also supplies SHA-256 for `JWK.thumbprint` and HMAC for `ACMEExternalAccountBinding`.
2. **`ACMECryptoBackend`:**
   - `generateKey(_: ACMEKeyAlgorithm) throws -> any ACMESigningKey` covers `.p256` (EC `prime256v1`) and `.rsa2048` (e = 65537).
   - `importKey(der:) throws -> any ACMESigningKey` reads PKCS#8 (EC or RSA), SEC1 `ECPrivateKey` and PKCS#1 `RSAPrivateKey`. `ACMEKeyDER.classify(_:)` already tells them apart, and `importKey(pem:)` is a protocol extension on top of it. Reject other curves and RSA sizes with `ACMECryptoError.unsupportedKey`.
   - `sha256(_:)` and `hmacSHA256(key:message:)`.
   - `makeTLSIdentity(key:chain:) throws -> TLSIdentity` builds the identity from `key.pkcs8` (or the native key) plus the DER chain, leaf first. The handshake must present the intermediates after the leaf. The manager passes the result to `TLSIdentityStore.replace(with:)`, so this is the only coupling to M19's Linux `TLSIdentity`. On macOS it is `InMemoryIdentity.viaPKCS12(privateKeyPKCS8:chain:)`. With OpenSSL it would be `SSL_CTX_use_PrivateKey` plus `SSL_CTX_use_certificate` and `SSL_CTX_add1_chain_cert`, or whatever M19's `TLSIdentity` takes. No PKCS#12 is needed.
3. **`ACMESigningKey` per key type:**
   - `algorithm`.
   - `jwk`, using `ECKeyEncoding.jwk(x963PublicKey:)` or `ACMEKeyDER.rsaJWK(modulus:exponent:)`.
   - `subjectPublicKeyInfo` (DER), using `ECKeyEncoding.subjectPublicKeyInfo(x963PublicKey:)` or `ACMEKeyDER.rsaSubjectPublicKeyInfo`.
   - `pkcs8` (DER), using `ECKeyEncoding.pkcs8(rawPrivateKey:x963PublicKey:)` or `ACMEKeyDER.rsaPKCS8(pkcs1:)`. `pemRepresentation` defaults to the PKCS#8 PEM.
   - `jwsSignature(for:)`: ES256 must be the **raw 64-byte `r || s`**, so convert OpenSSL's DER `ECDSA_SIG` with `ECDSA_SIG_get0` and left-pad each half to 32 bytes. RS256 is PKCS#1 v1.5 with SHA-256.
   - `x509Signature(for:)`: ECDSA is the **DER** `Ecdsa-Sig-Value` (OpenSSL's native output). RSA is PKCS#1 v1.5 with SHA-256.
   The DER helpers are platform-neutral, so the backend only needs raw key material (EC scalar and point, RSA PKCS#1) and the four primitives.
4. **Tests.** `Tests/ACMETests/CryptoSeamTests.swift` has `RecordingCryptoBackend`, which records every call and refuses keys it did not make. Its tests show that the client and the manager use nothing else. Run them, plus the RFC 7515/7638 vectors in `JWSTests` and the openssl cross-checks in `EncodingTests` and `RSABackendTests`, against the new backend. Tests that use `P256.Signing.PrivateKey`, `PKCS12`, `InMemoryIdentity` or `AnchoredTrustDelegate` directly stay macOS-only.

**`URLSession` on Linux.** `URLSessionACMETransport` stays the transport: Foundation's `URLSession`, from `FoundationNetworking` on Linux, which the transport imports when present. FoundationNetworking uses libcurl and never sends server-trust challenges to the delegate, so `AnchoredTrustDelegate` cannot exist there. On Linux, `URLSessionACMETransport(anchors:)` with non-empty anchors **fails closed**: every request throws `ACMEError.transport`. It never falls back to trusting the system roots for a private CA. With no anchors (Let's Encrypt), libcurl uses the system CA bundle (`/etc/ssl/certs`, `ca-certificates`). To trust a private CA such as Pebble's on Linux, there are two options. The first is a small `ACMETransport` over libcurl or OpenSSL with `CURLOPT_CAINFO_BLOB` or an `X509_STORE` holding the anchors. The second is to point libcurl at a CA file through its environment (`CURL_CA_BUNDLE`/`SSL_CERT_FILE`), which is process-wide and test-only. Pick one when the backend lands; the tests' `FakeACMEServer` is an in-memory transport and does not care.

**Done (#0165).** `Sources/ACME/OpenSSLACMECrypto.swift` is the OpenSSL 3 backend (EVP only: `EVP_PKEY_generate`, `d2i_AutoPrivateKey`, `EVP_DigestSign`, `EVP_Digest`, `EVP_Q_mac`; identities through M19's `TLSIdentity(privateKeyDER:chainDER:)`). For a private CA, `URLSessionACMETransport(anchors:)` on Linux sends requests through `OpenSSLAnchoredACMETransport` (`OpenSSLACMETransport.swift`): HTTP/1.1 with `Connection: close` over OpenSSL memory BIOs on a `BSDSocketTransport`, an `X509_STORE` holding only the anchors, `SSL_set1_host`/`X509_VERIFY_PARAM_set1_ip_asc` for the name, SNI for DNS names. Without anchors it stays on `URLSession` and the system CA bundle. Without the `OpenSSL` trait, `UnavailableACMECrypto` keeps the target compiling and `validateACME` rejects `tls.acme`. The tests run on Linux through `Tests/ACMETests/LinuxTestSupport.swift`, a CryptoKit-shaped `P256`/`SHA256`/`HMAC` over OpenSSL plus epoll stand-ins for `TCPListener`/`NWConnection`.
