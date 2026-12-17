// PhotonHTTP's glue over ngtcp2 (M19 #0162); see include/photon_quic.h. Not vendored code.
#define _GNU_SOURCE 1
#include "photon_quic.h"
#include "photon_ngtcp2_config.h"

#if defined(PHOTON_QUIC_AVAILABLE) && PHOTON_NGTCP2_ENABLED
#include <openssl/opensslv.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/rand.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/core_names.h>
#include <openssl/evp.h>
#include <pthread.h>

#if OPENSSL_VERSION_NUMBER >= 0x30500000L
/// Secret for stateless reset tokens (RFC 9000 §10.3), random per process.
static uint8_t photon_reset_secret[32];

int photon_quic_global_init(void) {
    if (ngtcp2_crypto_ossl_init() != 0) return -1;
    if (RAND_bytes(photon_reset_secret, sizeof photon_reset_secret) != 1) return -1;
    return 0;
}

ngtcp2_tstamp photon_quic_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ngtcp2_tstamp)ts.tv_sec * NGTCP2_SECONDS + (ngtcp2_tstamp)ts.tv_nsec;
}

// MARK: HKDF (#0220)

// ngtcp2's OpenSSL backend derives every QUIC secret, key, IV and header-protection key, and
// every stateless reset token, with EVP_KDF "HKDF": per call a new KDF context, the digest
// looked up by name, a new HMAC context and an OSSL_PARAM walk. A handshake makes about 40 of
// those calls, and that plumbing, not the hashing, was most of their cost. These replace them
// (ossl.c's wrapper renames the originals) with HMAC over a context each thread keeps per
// digest: one EVP_MAC_init per HMAC, nothing fetched or allocated. Per thread, so nothing is
// shared between engines. Anything unexpected (another digest, a failure) takes ngtcp2's path.

int photon_ngtcp2_vendor_hkdf_extract(uint8_t *dest, const ngtcp2_crypto_md *md, const uint8_t *secret,
                                      size_t secretlen, const uint8_t *salt, size_t saltlen);
int photon_ngtcp2_vendor_hkdf_expand(uint8_t *dest, size_t destlen, const ngtcp2_crypto_md *md,
                                     const uint8_t *secret, size_t secretlen, const uint8_t *info, size_t infolen);
int photon_ngtcp2_vendor_hkdf(uint8_t *dest, size_t destlen, const ngtcp2_crypto_md *md, const uint8_t *secret,
                              size_t secretlen, const uint8_t *salt, size_t saltlen, const uint8_t *info,
                              size_t infolen);

/// HMAC (fetched once per process; read-only afterwards) and the key that holds each thread's contexts.
static EVP_MAC *photon_hmac_algorithm;
static pthread_key_t photon_hmac_key;
static pthread_once_t photon_hmac_once = PTHREAD_ONCE_INIT;
/// Off for photon_quic_hkdf_selftest's reference run (thread-local, like the contexts).
static _Thread_local int photon_hkdf_use_vendor;

typedef struct {
    const EVP_MD *md[2];
    EVP_MAC_CTX *ctx[2];
} photon_hmac_contexts;

static void photon_hmac_contexts_free(void *pointer) {
    photon_hmac_contexts *contexts = pointer;
    for (int i = 0; i < 2; i++) EVP_MAC_CTX_free(contexts->ctx[i]);
    free(contexts);
}

static void photon_hmac_setup(void) {
    if (pthread_key_create(&photon_hmac_key, photon_hmac_contexts_free) != 0) return;
    photon_hmac_algorithm = EVP_MAC_fetch(NULL, "HMAC", NULL);
}

/// This thread's HMAC context for `md` (SHA-256 or SHA-384, the TLS 1.3 QUIC suites' hashes), or NULL.
static EVP_MAC_CTX *photon_hmac_context(const EVP_MD *md) {
    if (md == NULL || photon_hkdf_use_vendor) return NULL;
    pthread_once(&photon_hmac_once, photon_hmac_setup);
    if (photon_hmac_algorithm == NULL) return NULL;
    photon_hmac_contexts *contexts = pthread_getspecific(photon_hmac_key);
    if (contexts == NULL) {
        contexts = calloc(1, sizeof *contexts);
        if (contexts == NULL) return NULL;
        if (pthread_setspecific(photon_hmac_key, contexts) != 0) { free(contexts); return NULL; }
    }
    for (int i = 0; i < 2; i++) {
        if (contexts->md[i] == md) return contexts->ctx[i];
    }
    const char *name;
    int slot;
    if (EVP_MD_is_a(md, "SHA2-256")) { name = "SHA2-256"; slot = 0; }
    else if (EVP_MD_is_a(md, "SHA2-384")) { name = "SHA2-384"; slot = 1; }
    else return NULL;
    if (contexts->ctx[slot] == NULL) {
        EVP_MAC_CTX *ctx = EVP_MAC_CTX_new(photon_hmac_algorithm);
        if (ctx == NULL) return NULL;
        OSSL_PARAM params[] = {
            OSSL_PARAM_construct_utf8_string(OSSL_MAC_PARAM_DIGEST, (char *)name, 0),
            OSSL_PARAM_construct_end(),
        };
        if (EVP_MAC_CTX_set_params(ctx, params) != 1) { EVP_MAC_CTX_free(ctx); return NULL; }
        contexts->ctx[slot] = ctx;
    }
    // Another EVP_MD object for the same digest (EVP_sha256() and a fetched one) shares the slot.
    contexts->md[slot] = md;
    return contexts->ctx[slot];
}

/// HMAC(key, a || b || c) into `out` (at least the digest's size). 0 on success.
static int photon_hmac(EVP_MAC_CTX *ctx, size_t mdlen, uint8_t *out, const uint8_t *key, size_t keylen,
                       const uint8_t *a, size_t alen, const uint8_t *b, size_t blen,
                       const uint8_t *c, size_t clen) {
    // An empty key is the same as a zero key of any length up to the block size (RFC 2104), and
    // EVP_MAC_init with no key would reuse the previous one.
    static const uint8_t zeros[64];
    if (keylen == 0) { key = zeros; keylen = mdlen; }
    size_t written = 0;
    if (EVP_MAC_init(ctx, key, keylen, NULL) != 1) return -1;
    if (alen > 0 && EVP_MAC_update(ctx, a, alen) != 1) return -1;
    if (blen > 0 && EVP_MAC_update(ctx, b, blen) != 1) return -1;
    if (clen > 0 && EVP_MAC_update(ctx, c, clen) != 1) return -1;
    if (EVP_MAC_final(ctx, out, &written, 64) != 1 || written != mdlen) return -1;
    return 0;
}

static int photon_hkdf_expand_with(EVP_MAC_CTX *ctx, size_t mdlen, uint8_t *dest, size_t destlen,
                                   const uint8_t *prk, size_t prklen, const uint8_t *info, size_t infolen) {
    if (destlen > 255 * mdlen) return -1;
    uint8_t block[64];
    size_t blocklen = 0;
    uint8_t counter = 1;
    int rv = 0;
    for (size_t done = 0; done < destlen; counter++) {
        if (photon_hmac(ctx, mdlen, block, prk, prklen, block, blocklen, info, infolen, &counter, 1) != 0) {
            rv = -1;
            break;
        }
        blocklen = mdlen;
        size_t n = destlen - done < mdlen ? destlen - done : mdlen;
        memcpy(dest + done, block, n);
        done += n;
    }
    OPENSSL_cleanse(block, sizeof block);
    return rv;
}

int ngtcp2_crypto_hkdf_extract(uint8_t *dest, const ngtcp2_crypto_md *md, const uint8_t *secret,
                               size_t secretlen, const uint8_t *salt, size_t saltlen) {
    EVP_MAC_CTX *ctx = photon_hmac_context(md->native_handle);
    size_t mdlen = ctx ? (size_t)EVP_MD_get_size(md->native_handle) : 0;
    if (ctx != NULL && photon_hmac(ctx, mdlen, dest, salt, saltlen, secret, secretlen, NULL, 0, NULL, 0) == 0) return 0;
    return photon_ngtcp2_vendor_hkdf_extract(dest, md, secret, secretlen, salt, saltlen);
}

int ngtcp2_crypto_hkdf_expand(uint8_t *dest, size_t destlen, const ngtcp2_crypto_md *md, const uint8_t *secret,
                              size_t secretlen, const uint8_t *info, size_t infolen) {
    EVP_MAC_CTX *ctx = photon_hmac_context(md->native_handle);
    size_t mdlen = ctx ? (size_t)EVP_MD_get_size(md->native_handle) : 0;
    if (ctx != NULL && photon_hkdf_expand_with(ctx, mdlen, dest, destlen, secret, secretlen, info, infolen) == 0) return 0;
    return photon_ngtcp2_vendor_hkdf_expand(dest, destlen, md, secret, secretlen, info, infolen);
}

int ngtcp2_crypto_hkdf(uint8_t *dest, size_t destlen, const ngtcp2_crypto_md *md, const uint8_t *secret,
                       size_t secretlen, const uint8_t *salt, size_t saltlen, const uint8_t *info, size_t infolen) {
    EVP_MAC_CTX *ctx = photon_hmac_context(md->native_handle);
    if (ctx != NULL) {
        size_t mdlen = (size_t)EVP_MD_get_size(md->native_handle);
        uint8_t prk[64];
        int rv = photon_hmac(ctx, mdlen, prk, salt, saltlen, secret, secretlen, NULL, 0, NULL, 0);
        if (rv == 0) rv = photon_hkdf_expand_with(ctx, mdlen, dest, destlen, prk, mdlen, info, infolen);
        OPENSSL_cleanse(prk, sizeof prk);
        if (rv == 0) return 0;
    }
    return photon_ngtcp2_vendor_hkdf(dest, destlen, md, secret, secretlen, salt, saltlen, info, infolen);
}

int photon_quic_hkdf_selftest(void) {
    static const char *names[] = {"SHA2-256", "SHA2-384"};
    static const size_t lengths[] = {1, 12, 16, 32, 33, 48, 64, 100};
    int mismatches = 0;
    uint8_t secret[80], salt[40], info[60], fast[100], reference[100];
    for (int d = 0; d < 2; d++) {
        EVP_MD *digest = EVP_MD_fetch(NULL, names[d], NULL);
        if (digest == NULL) return -1;
        ngtcp2_crypto_md md;
        md.native_handle = digest;
        for (size_t round = 0; round < sizeof lengths / sizeof lengths[0]; round++) {
            size_t length = lengths[round];
            size_t secretlen = round * 9 % sizeof secret + 1;
            size_t saltlen = round % 3 == 0 ? 0 : round * 5 % sizeof salt;
            size_t infolen = round * 7 % sizeof info;
            if (RAND_bytes(secret, sizeof secret) != 1 || RAND_bytes(salt, sizeof salt) != 1 ||
                RAND_bytes(info, sizeof info) != 1) {
                EVP_MD_free(digest);
                return -1;
            }
            size_t mdlen = (size_t)EVP_MD_get_size(digest);
            for (int kind = 0; kind < 3; kind++) {
                int a, b;
                photon_hkdf_use_vendor = 0;
                if (kind == 0) a = ngtcp2_crypto_hkdf_extract(fast, &md, secret, secretlen, salt, saltlen);
                else if (kind == 1) a = ngtcp2_crypto_hkdf_expand(fast, length, &md, secret, secretlen, info, infolen);
                else a = ngtcp2_crypto_hkdf(fast, length, &md, secret, secretlen, salt, saltlen, info, infolen);
                photon_hkdf_use_vendor = 1;
                if (kind == 0) b = photon_ngtcp2_vendor_hkdf_extract(reference, &md, secret, secretlen, salt, saltlen);
                else if (kind == 1) b = photon_ngtcp2_vendor_hkdf_expand(reference, length, &md, secret, secretlen, info, infolen);
                else b = photon_ngtcp2_vendor_hkdf(reference, length, &md, secret, secretlen, salt, saltlen, info, infolen);
                photon_hkdf_use_vendor = 0;
                size_t compared = kind == 0 ? mdlen : length;
                if (a != 0 || b != 0 || memcmp(fast, reference, compared) != 0) mismatches++;
            }
        }
        EVP_MD_free(digest);
    }
    // The fast path really ran (not the fallback): this thread has a SHA-256 context.
    photon_hmac_contexts *contexts = pthread_getspecific(photon_hmac_key);
    if (contexts == NULL || contexts->ctx[0] == NULL) return -1;
    return mismatches;
}

// MARK: TLS context

typedef struct {
    unsigned char *wire;
    unsigned int length;
} photon_quic_alpn;

static int photon_quic_alpn_select(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                                   const unsigned char *in, unsigned int inlen, void *arg) {
    (void)ssl;
    const photon_quic_alpn *alpn = (const photon_quic_alpn *)arg;
    unsigned char *selected = NULL;
    unsigned char selectedLength = 0;
    if (alpn == NULL || alpn->length == 0 ||
        SSL_select_next_proto(&selected, &selectedLength, alpn->wire, alpn->length, in, inlen)
            != OPENSSL_NPN_NEGOTIATED) {
        // QUIC requires ALPN (RFC 9001 §8.1): no common protocol ends the handshake.
        return SSL_TLSEXT_ERR_ALERT_FATAL;
    }
    *out = selected;
    *outlen = selectedLength;
    return SSL_TLSEXT_ERR_OK;
}

SSL_CTX *photon_quic_ssl_ctx_new(SSL_CTX *identity, const unsigned char *alpn, unsigned int alpn_length,
                                 const uint8_t *ticket_key, size_t ticket_key_length) {
    X509 *certificate = SSL_CTX_get0_certificate(identity);
    EVP_PKEY *key = SSL_CTX_get0_privatekey(identity);
    if (certificate == NULL || key == NULL) return NULL;
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (ctx == NULL) return NULL;
    SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE | SSL_OP_NO_RENEGOTIATION);
    STACK_OF(X509) *chain = NULL;
    SSL_CTX_get0_chain_certs(identity, &chain);
    if (SSL_CTX_use_certificate(ctx, certificate) != 1 || SSL_CTX_use_PrivateKey(ctx, key) != 1) goto fail;
    for (int i = 0; chain != NULL && i < sk_X509_num(chain); i++) {
        if (SSL_CTX_add1_chain_cert(ctx, sk_X509_value(chain, i)) != 1) goto fail;
    }
    if (SSL_CTX_check_private_key(ctx) != 1) goto fail;
    // #0223: stateless TLS 1.3 tickets under the identity's key instead of this context's own
    // random one, so a client resumes on whichever engine its next connection lands. The key
    // is copied into the context; nothing is shared with the other engines' contexts.
    if (ticket_key != NULL) {
        if (ticket_key_length != PHOTON_QUIC_TICKET_KEY_LENGTH) goto fail;
        if (SSL_CTX_set_tlsext_ticket_keys(ctx, (void *)ticket_key, (long)ticket_key_length) != 1) goto fail;
    }
    photon_quic_alpn *list = calloc(1, sizeof *list);
    if (list == NULL) goto fail;
    list->wire = malloc(alpn_length > 0 ? alpn_length : 1);
    if (list->wire == NULL) { free(list); goto fail; }
    memcpy(list->wire, alpn, alpn_length);
    list->length = alpn_length;
    SSL_CTX_set_app_data(ctx, list);
    SSL_CTX_set_alpn_select_cb(ctx, photon_quic_alpn_select, list);
    return ctx;
fail:
    SSL_CTX_free(ctx);
    return NULL;
}

SSL_CTX *photon_quic_identity_from_pkcs12(const uint8_t *bytes, size_t length, const char *password) {
    const unsigned char *cursor = bytes;
    PKCS12 *pkcs12 = d2i_PKCS12(NULL, &cursor, (long)length);
    if (pkcs12 == NULL) return NULL;
    EVP_PKEY *key = NULL;
    X509 *leaf = NULL;
    STACK_OF(X509) *extra = NULL;
    SSL_CTX *ctx = NULL;
    if (PKCS12_parse(pkcs12, password, &key, &leaf, &extra) != 1 || key == NULL || leaf == NULL) goto done;
    ctx = SSL_CTX_new(TLS_server_method());
    if (ctx == NULL) goto done;
    if (SSL_CTX_use_certificate(ctx, leaf) != 1 || SSL_CTX_use_PrivateKey(ctx, key) != 1) goto fail;
    for (int i = 0; extra != NULL && i < sk_X509_num(extra); i++) {
        X509 *certificate = sk_X509_value(extra, i);
        // Self-issued roots are left out, as the Security.framework identity does (#0147).
        if (X509_check_issued(certificate, certificate) == X509_V_OK) continue;
        if (SSL_CTX_add1_chain_cert(ctx, certificate) != 1) goto fail;
    }
    goto done;
fail:
    SSL_CTX_free(ctx);
    ctx = NULL;
done:
    EVP_PKEY_free(key);
    X509_free(leaf);
    sk_X509_pop_free(extra, X509_free);
    PKCS12_free(pkcs12);
    ERR_clear_error();
    return ctx;
}

void photon_quic_identity_free(SSL_CTX *ctx) { SSL_CTX_free(ctx); }

void photon_quic_ssl_ctx_free(SSL_CTX *ctx) {
    if (ctx == NULL) return;
    photon_quic_alpn *list = SSL_CTX_get_app_data(ctx);
    SSL_CTX_free(ctx);
    if (list != NULL) {
        free(list->wire);
        free(list);
    }
}

// MARK: Session ticket self-test (#0223)

/// One TLS 1.3 handshake between `client` and `server` over a memory BIO pair, offering
/// `offer` (or no session). Reads the server's tickets; `*received` gets the client's session
/// (a reference) when not NULL, `*reused` whether the handshake resumed. 0 on success.
static int photon_tls_pair(SSL_CTX *client, SSL_CTX *server, SSL_SESSION *offer, SSL_SESSION **received, int *reused) {
    static const unsigned char alpn[] = {2, 'h', '3'};
    int rv = -1;
    SSL *c = SSL_new(client), *s = SSL_new(server);
    BIO *cb = NULL, *sb = NULL;
    if (c == NULL || s == NULL || BIO_new_bio_pair(&cb, 0, &sb, 0) != 1) goto done;
    SSL_set_bio(c, cb, cb);
    SSL_set_bio(s, sb, sb);
    SSL_set_connect_state(c);
    SSL_set_accept_state(s);
    if (SSL_set_alpn_protos(c, alpn, sizeof alpn) != 0 || SSL_set_tlsext_host_name(c, "localhost") != 1) goto done;
    if (offer != NULL && SSL_set_session(c, offer) != 1) goto done;
    int client_done = 0, server_done = 0;
    for (int i = 0; i < 64 && !(client_done && server_done); i++) {
        if (!client_done) {
            int r = SSL_do_handshake(c);
            if (r == 1) client_done = 1;
            else if (SSL_get_error(c, r) != SSL_ERROR_WANT_READ && SSL_get_error(c, r) != SSL_ERROR_WANT_WRITE) goto done;
        }
        if (!server_done) {
            int r = SSL_do_handshake(s);
            if (r == 1) server_done = 1;
            else if (SSL_get_error(s, r) != SSL_ERROR_WANT_READ && SSL_get_error(s, r) != SSL_ERROR_WANT_WRITE) goto done;
        }
    }
    if (!client_done || !server_done) goto done;
    unsigned char byte;
    (void)SSL_read(c, &byte, 1);   // processes the NewSessionTicket messages; no data follows
    *reused = SSL_session_reused(c) ? 1 : 0;
    if (received != NULL) *received = SSL_get1_session(c);
    rv = 0;
done:
    ERR_clear_error();
    if (c != NULL) { SSL_set_shutdown(c, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN); SSL_free(c); }
    if (s != NULL) { SSL_set_shutdown(s, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN); SSL_free(s); }
    return rv;
}

int photon_quic_ticket_selftest(const uint8_t *pkcs12, size_t length, const char *password) {
    static const unsigned char alpn[] = {2, 'h', '3'};
    uint8_t key[PHOTON_QUIC_TICKET_KEY_LENGTH], other[PHOTON_QUIC_TICKET_KEY_LENGTH];
    if (RAND_bytes(key, sizeof key) != 1 || RAND_bytes(other, sizeof other) != 1) return -1;
    SSL_CTX *identity = photon_quic_identity_from_pkcs12(pkcs12, length, password);
    if (identity == NULL) return -1;
    SSL_CTX *first = photon_quic_ssl_ctx_new(identity, alpn, sizeof alpn, key, sizeof key);
    SSL_CTX *second = photon_quic_ssl_ctx_new(identity, alpn, sizeof alpn, key, sizeof key);
    SSL_CTX *rotated = photon_quic_ssl_ctx_new(identity, alpn, sizeof alpn, other, sizeof other);
    SSL_CTX *client = SSL_CTX_new(TLS_client_method());
    int result = -1;
    SSL_SESSION *session = NULL;
    if (first == NULL || second == NULL || rotated == NULL || client == NULL) goto done;
    SSL_CTX_set_min_proto_version(client, TLS1_3_VERSION);
    SSL_CTX_set_verify(client, SSL_VERIFY_NONE, NULL);
    result = 0;
    int reused = 0;
    if (photon_tls_pair(client, first, NULL, &session, &reused) != 0 || session == NULL || reused
        || !SSL_SESSION_has_ticket(session)) result |= 1;
    if (session == NULL || photon_tls_pair(client, second, session, NULL, &reused) != 0 || !reused) result |= 2;
    if (session == NULL || photon_tls_pair(client, rotated, session, NULL, &reused) != 0 || reused) result |= 4;
done:
    SSL_SESSION_free(session);
    SSL_CTX_free(client);
    photon_quic_ssl_ctx_free(first);
    photon_quic_ssl_ctx_free(second);
    photon_quic_ssl_ctx_free(rotated);
    photon_quic_identity_free(identity);
    return result;
}

// MARK: Connections

struct photon_quic_conn {
    ngtcp2_conn *conn;
    SSL *ssl;
    ngtcp2_crypto_ossl_ctx *ossl;
    ngtcp2_crypto_conn_ref ref;
};

static ngtcp2_conn *photon_quic_get_conn(ngtcp2_crypto_conn_ref *ref) {
    return ((photon_quic_conn *)ref->user_data)->conn;
}

static void photon_quic_rand(uint8_t *dest, size_t destlen, const ngtcp2_rand_ctx *rand_ctx) {
    (void)rand_ctx;
    (void)RAND_bytes(dest, (int)destlen);
}

int photon_quic_fill_connection_id(ngtcp2_cid *cid, uint8_t *token, size_t cidlen, uint8_t shard) {
    if (cidlen == 0 || RAND_bytes(cid->data, (int)cidlen) != 1) return NGTCP2_ERR_CALLBACK_FAILURE;
    cid->data[0] = shard;
    cid->datalen = cidlen;
    if (ngtcp2_crypto_generate_stateless_reset_token(token, photon_reset_secret, sizeof photon_reset_secret, cid) != 0) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    return 0;
}

static int photon_quic_new_connection_id(ngtcp2_conn *conn, ngtcp2_cid *cid, uint8_t *token,
                                         size_t cidlen, void *user_data) {
    (void)conn;
    (void)user_data;
    return photon_quic_fill_connection_id(cid, token, cidlen, 0);
}

photon_quic_conn *photon_quic_server_new(SSL_CTX *ctx, const ngtcp2_pkt_hd *hd, const ngtcp2_path *path,
                                         const ngtcp2_callbacks *app, const photon_quic_params *params,
                                         uint8_t shard, void *user_data, int *error) {
    *error = -1;
    photon_quic_conn *c = calloc(1, sizeof *c);
    if (c == NULL) return NULL;

    ngtcp2_callbacks callbacks = *app;
    callbacks.recv_client_initial = ngtcp2_crypto_recv_client_initial_cb;
    callbacks.recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb;
    callbacks.encrypt = ngtcp2_crypto_encrypt_cb;
    callbacks.decrypt = ngtcp2_crypto_decrypt_cb;
    callbacks.hp_mask = ngtcp2_crypto_hp_mask_cb;
    callbacks.update_key = ngtcp2_crypto_update_key_cb;
    callbacks.delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb;
    callbacks.delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
    callbacks.get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb;
    callbacks.version_negotiation = ngtcp2_crypto_version_negotiation_cb;
    callbacks.rand = photon_quic_rand;
    if (callbacks.get_new_connection_id == NULL) {
        callbacks.get_new_connection_id = photon_quic_new_connection_id;
    }

    ngtcp2_settings settings;
    ngtcp2_settings_default(&settings);
    settings.initial_ts = photon_quic_now();
    if (params->ack_threshold > 0) settings.ack_thresh = (size_t)params->ack_threshold;

    ngtcp2_transport_params tp;
    ngtcp2_transport_params_default(&tp);
    tp.initial_max_streams_bidi = params->max_streams_bidi;
    tp.initial_max_streams_uni = params->max_streams_uni;
    tp.initial_max_data = params->max_data;
    tp.initial_max_stream_data_bidi_local = params->max_stream_data_bidi_local;
    tp.initial_max_stream_data_bidi_remote = params->max_stream_data_bidi_remote;
    tp.initial_max_stream_data_uni = params->max_stream_data_uni;
    tp.max_idle_timeout = params->idle_timeout_ns;
    tp.original_dcid = hd->dcid;
    tp.original_dcid_present = 1;
    // #0229: room for the client's connection IDs beyond RFC 9000's default 2. After a
    // migration ngtcp2 keeps the old path's ID while it checks that path (up to about 3 s);
    // with only 2 the client's next migration in that time found no unused ID and its
    // PATH_CHALLENGE went unanswered. Costs the server nothing per connection (the IDs are the
    // client's; the server's own routes depend on the client's limit).
    tp.active_connection_id_limit = 4;

    ngtcp2_cid scid;
    scid.datalen = 18;
    if (RAND_bytes(scid.data, (int)scid.datalen) != 1) goto fail;
    scid.data[0] = shard;

    int rv = ngtcp2_conn_server_new(&c->conn, &hd->scid, &scid, path, hd->version, &callbacks,
                                    &settings, &tp, NULL, user_data);
    if (rv != 0) {
        *error = rv;
        c->conn = NULL;
        goto fail;
    }
    c->ssl = SSL_new(ctx);
    if (c->ssl == NULL) goto fail;
    c->ref.get_conn = photon_quic_get_conn;
    c->ref.user_data = c;
    SSL_set_app_data(c->ssl, &c->ref);
    SSL_set_accept_state(c->ssl);
    if (ngtcp2_crypto_ossl_configure_server_session(c->ssl) != 0) goto fail;
    if (ngtcp2_crypto_ossl_ctx_new(&c->ossl, c->ssl) != 0) goto fail;
    ngtcp2_conn_set_tls_native_handle(c->conn, c->ossl);
    *error = 0;
    return c;
fail:
    photon_quic_conn_free(c);
    return NULL;
}

// MARK: Client probe Initial (tests, #0237)

#include "shared.h"

ngtcp2_ssize photon_quic_write_client_probe_initial(uint8_t *dest, size_t destlen, uint32_t version,
                                                    const ngtcp2_cid *dcid, const ngtcp2_cid *scid,
                                                    int64_t pkt_num) {
    enum { datagram = 1200, tag = 16 };
    uint8_t rx_secret[NGTCP2_CRYPTO_INITIAL_SECRETLEN], tx_secret[NGTCP2_CRYPTO_INITIAL_SECRETLEN];
    uint8_t initial_secret[NGTCP2_CRYPTO_INITIAL_SECRETLEN];
    uint8_t key[NGTCP2_CRYPTO_INITIAL_KEYLEN], iv[NGTCP2_CRYPTO_INITIAL_IVLEN], hp_key[NGTCP2_CRYPTO_INITIAL_KEYLEN];
    uint8_t plain[datagram], nonce[NGTCP2_CRYPTO_INITIAL_IVLEN], mask[64];   // the cipher writes a whole block
    ngtcp2_crypto_ctx ctx;
    ngtcp2_crypto_aead_ctx aead_ctx = {0};
    ngtcp2_crypto_cipher_ctx hp_ctx = {0};
    ngtcp2_ssize written = -1;
    if (destlen < datagram || version != NGTCP2_PROTO_VER_V1) return -1;
    ngtcp2_crypto_ctx_initial(&ctx);
    // The client's Initial keys come from the destination ID it chose (RFC 9001 §5.2).
    if (ngtcp2_crypto_derive_initial_secrets(rx_secret, tx_secret, initial_secret, version, dcid,
                                             NGTCP2_CRYPTO_SIDE_CLIENT) != 0 ||
        ngtcp2_crypto_derive_packet_protection_key(key, iv, hp_key, version, &ctx.aead, &ctx.md, tx_secret,
                                                   NGTCP2_CRYPTO_INITIAL_SECRETLEN) != 0) {
        return -1;
    }
    if (ngtcp2_crypto_aead_ctx_encrypt_init(&aead_ctx, &ctx.aead, key, NGTCP2_CRYPTO_INITIAL_IVLEN) != 0 ||
        ngtcp2_crypto_cipher_ctx_encrypt_init(&hp_ctx, &ctx.hp, hp_key) != 0) {
        goto end;
    }
    // Long header (RFC 9000 §17.2.2): Initial, 4-byte packet number, no token, 2-byte length.
    size_t n = 0;
    dest[n++] = 0xc0 | 0x03;
    dest[n++] = (uint8_t)(version >> 24); dest[n++] = (uint8_t)(version >> 16);
    dest[n++] = (uint8_t)(version >> 8); dest[n++] = (uint8_t)version;
    dest[n++] = (uint8_t)dcid->datalen; memcpy(dest + n, dcid->data, dcid->datalen); n += dcid->datalen;
    dest[n++] = (uint8_t)scid->datalen; memcpy(dest + n, scid->data, scid->datalen); n += scid->datalen;
    dest[n++] = 0;   // token length
    size_t pn_offset = n + 2;
    size_t payload = datagram - pn_offset - 4 - tag;   // PING, then PADDING to 1200 bytes
    size_t length = 4 + payload + tag;
    dest[n++] = 0x40 | (uint8_t)(length >> 8); dest[n++] = (uint8_t)length;
    for (int i = 3; i >= 0; --i) dest[n++] = (uint8_t)(pkt_num >> (8 * i));
    memset(plain, 0, payload);
    plain[0] = 0x01;   // PING
    memcpy(nonce, iv, sizeof nonce);
    for (int i = 0; i < 8; ++i) nonce[sizeof nonce - 1 - i] ^= (uint8_t)(pkt_num >> (8 * i));
    if (ngtcp2_crypto_encrypt(dest + n, &ctx.aead, &aead_ctx, plain, payload, nonce, sizeof nonce, dest, n) != 0) {
        goto end;
    }
    if (ngtcp2_crypto_hp_mask(mask, &ctx.hp, &hp_ctx, dest + pn_offset + 4) != 0) goto end;
    dest[0] ^= mask[0] & 0x0f;
    for (int i = 0; i < 4; ++i) dest[pn_offset + i] ^= mask[1 + i];
    written = (ngtcp2_ssize)(n + payload + tag);
end:
    ngtcp2_crypto_cipher_ctx_free(&hp_ctx);
    ngtcp2_crypto_aead_ctx_free(&aead_ctx);
    return written;
}

// MARK: Client (sws-bench h3load, #0218)

SSL_CTX *photon_quic_insecure_client_ssl_ctx_new(const char *groups) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (ctx == NULL) return NULL;
    SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
    if (groups != NULL && SSL_CTX_set1_groups_list(ctx, groups) != 1) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    return ctx;
}

/// The client context's newest session (#0223), confined to the thread that uses the context.
typedef struct {
    SSL_SESSION *latest;
} photon_quic_session_store;

static int photon_quic_new_session(SSL *ssl, SSL_SESSION *session) {
    photon_quic_session_store *store = SSL_CTX_get_app_data(SSL_get_SSL_CTX(ssl));
    if (store == NULL || !SSL_SESSION_is_resumable(session)) return 0;
    SSL_SESSION_free(store->latest);
    store->latest = session;
    return 1;   // the store owns the reference
}

int photon_quic_client_enable_resumption(SSL_CTX *ctx) {
    if (SSL_CTX_get_app_data(ctx) != NULL) return 0;
    photon_quic_session_store *store = calloc(1, sizeof *store);
    if (store == NULL) return -1;
    SSL_CTX_set_app_data(ctx, store);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL_STORE);
    SSL_CTX_sess_set_new_cb(ctx, photon_quic_new_session);
    return 0;
}

void photon_quic_client_ssl_ctx_free(SSL_CTX *ctx) {
    if (ctx == NULL) return;
    photon_quic_session_store *store = SSL_CTX_get_app_data(ctx);
    SSL_CTX_free(ctx);
    if (store != NULL) {
        SSL_SESSION_free(store->latest);
        free(store);
    }
}

int photon_quic_conn_resumed(photon_quic_conn *conn) {
    return conn->ssl != NULL && SSL_session_reused(conn->ssl) ? 1 : 0;
}

photon_quic_conn *photon_quic_client_new(SSL_CTX *ctx, const ngtcp2_path *path, const ngtcp2_callbacks *app,
                                         const photon_quic_client_params *params, const char *server_name,
                                         const unsigned char *alpn, unsigned int alpn_length,
                                         void *user_data, int *error) {
    *error = -1;
    photon_quic_conn *c = calloc(1, sizeof *c);
    if (c == NULL) return NULL;

    ngtcp2_callbacks callbacks = *app;
    callbacks.client_initial = ngtcp2_crypto_client_initial_cb;
    callbacks.recv_retry = ngtcp2_crypto_recv_retry_cb;
    callbacks.recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb;
    callbacks.encrypt = ngtcp2_crypto_encrypt_cb;
    callbacks.decrypt = ngtcp2_crypto_decrypt_cb;
    callbacks.hp_mask = ngtcp2_crypto_hp_mask_cb;
    callbacks.update_key = ngtcp2_crypto_update_key_cb;
    callbacks.delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb;
    callbacks.delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
    callbacks.get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb;
    callbacks.version_negotiation = ngtcp2_crypto_version_negotiation_cb;
    callbacks.rand = photon_quic_rand;
    if (callbacks.get_new_connection_id == NULL) {
        callbacks.get_new_connection_id = photon_quic_new_connection_id;
    }

    ngtcp2_settings settings;
    ngtcp2_settings_default(&settings);
    settings.initial_ts = photon_quic_now();
    settings.no_pmtud = 1;   // loopback: no path MTU probes
    if (params->handshake_timeout_ns > 0) settings.handshake_timeout = params->handshake_timeout_ns;

    ngtcp2_transport_params tp;
    ngtcp2_transport_params_default(&tp);
    tp.initial_max_streams_bidi = params->max_streams_bidi;
    tp.initial_max_streams_uni = params->max_streams_uni;
    tp.initial_max_data = params->max_data;
    tp.initial_max_stream_data_bidi_local = params->max_stream_data_bidi_local;
    tp.initial_max_stream_data_uni = params->max_stream_data_uni;
    tp.max_idle_timeout = params->idle_timeout_ns;

    ngtcp2_cid dcid, scid;
    dcid.datalen = 18;
    scid.datalen = 16;
    if (RAND_bytes(dcid.data, (int)dcid.datalen) != 1 || RAND_bytes(scid.data, (int)scid.datalen) != 1) goto fail;

    int rv = ngtcp2_conn_client_new(&c->conn, &dcid, &scid, path, NGTCP2_PROTO_VER_V1, &callbacks,
                                    &settings, &tp, NULL, user_data);
    if (rv != 0) {
        *error = rv;
        c->conn = NULL;
        goto fail;
    }
    c->ssl = SSL_new(ctx);
    if (c->ssl == NULL) goto fail;
    c->ref.get_conn = photon_quic_get_conn;
    c->ref.user_data = c;
    SSL_set_app_data(c->ssl, &c->ref);
    SSL_set_connect_state(c->ssl);
    if (alpn_length > 0 && SSL_set_alpn_protos(c->ssl, alpn, alpn_length) != 0) goto fail;
    if (server_name != NULL && SSL_set_tlsext_host_name(c->ssl, server_name) != 1) goto fail;
    photon_quic_session_store *store = SSL_CTX_get_app_data(ctx);
    if (store != NULL && store->latest != NULL && SSL_set_session(c->ssl, store->latest) != 1) goto fail;
    if (ngtcp2_crypto_ossl_configure_client_session(c->ssl) != 0) goto fail;
    if (ngtcp2_crypto_ossl_ctx_new(&c->ossl, c->ssl) != 0) goto fail;
    ngtcp2_conn_set_tls_native_handle(c->conn, c->ossl);
    *error = 0;
    return c;
fail:
    photon_quic_conn_free(c);
    return NULL;
}

ngtcp2_conn *photon_quic_conn_get(photon_quic_conn *conn) { return conn->conn; }
SSL *photon_quic_conn_ssl(photon_quic_conn *conn) { return conn->ssl; }

void photon_quic_conn_alpn(photon_quic_conn *conn, const unsigned char **data, unsigned int *length) {
    *data = NULL;
    *length = 0;
    if (conn->ssl != NULL) SSL_get0_alpn_selected(conn->ssl, data, length);
}

void photon_quic_conn_free(photon_quic_conn *conn) {
    if (conn == NULL) return;
    if (conn->conn != NULL) ngtcp2_conn_del(conn->conn);
    if (conn->ssl != NULL) {
        SSL_set_app_data(conn->ssl, NULL);
        // QUIC ends a connection with CONNECTION_CLOSE, never a TLS close_notify. Without this,
        // SSL_free treats the connection as broken off: it marks the session not resumable
        // (the client's stored ticket then never resumes, #0223) and takes its context's
        // session-cache lock to remove it from the cache.
        SSL_set_shutdown(conn->ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
        SSL_free(conn->ssl);
    }
    if (conn->ossl != NULL) ngtcp2_crypto_ossl_ctx_del(conn->ossl);
    free(conn);
}

#else // OpenSSL older than 3.5: no QUIC TLS API

int photon_quic_hkdf_selftest(void) { return -1; }

int photon_quic_global_init(void) { return -1; }
ngtcp2_tstamp photon_quic_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ngtcp2_tstamp)ts.tv_sec * NGTCP2_SECONDS + (ngtcp2_tstamp)ts.tv_nsec;
}
SSL_CTX *photon_quic_ssl_ctx_new(SSL_CTX *identity, const unsigned char *alpn, unsigned int alpn_length,
                                 const uint8_t *ticket_key, size_t ticket_key_length) {
    (void)identity; (void)alpn; (void)alpn_length; (void)ticket_key; (void)ticket_key_length;
    return NULL;
}
int photon_quic_client_enable_resumption(SSL_CTX *ctx) { (void)ctx; return -1; }
int photon_quic_ticket_selftest(const uint8_t *pkcs12, size_t length, const char *password) {
    (void)pkcs12; (void)length; (void)password;
    return -1;
}
void photon_quic_client_ssl_ctx_free(SSL_CTX *ctx) { (void)ctx; }
int photon_quic_conn_resumed(photon_quic_conn *conn) { (void)conn; return 0; }
void photon_quic_ssl_ctx_free(SSL_CTX *ctx) { (void)ctx; }
SSL_CTX *photon_quic_identity_from_pkcs12(const uint8_t *bytes, size_t length, const char *password) {
    (void)bytes; (void)length; (void)password;
    return NULL;
}
void photon_quic_identity_free(SSL_CTX *ctx) { (void)ctx; }
photon_quic_conn *photon_quic_server_new(SSL_CTX *ctx, const ngtcp2_pkt_hd *hd, const ngtcp2_path *path,
                                         const ngtcp2_callbacks *app, const photon_quic_params *params,
                                         uint8_t shard, void *user_data, int *error) {
    (void)ctx; (void)hd; (void)path; (void)app; (void)params; (void)shard; (void)user_data;
    *error = -1;
    return NULL;
}
SSL_CTX *photon_quic_insecure_client_ssl_ctx_new(const char *groups) { (void)groups; return NULL; }
photon_quic_conn *photon_quic_client_new(SSL_CTX *ctx, const ngtcp2_path *path, const ngtcp2_callbacks *app,
                                         const photon_quic_client_params *params, const char *server_name,
                                         const unsigned char *alpn, unsigned int alpn_length,
                                         void *user_data, int *error) {
    (void)ctx; (void)path; (void)app; (void)params; (void)server_name; (void)alpn; (void)alpn_length;
    (void)user_data;
    *error = -1;
    return NULL;
}
ngtcp2_conn *photon_quic_conn_get(photon_quic_conn *conn) { (void)conn; return NULL; }
ngtcp2_ssize photon_quic_write_client_probe_initial(uint8_t *dest, size_t destlen, uint32_t version,
                                                    const ngtcp2_cid *dcid, const ngtcp2_cid *scid,
                                                    int64_t pkt_num) {
    (void)dest; (void)destlen; (void)version; (void)dcid; (void)scid; (void)pkt_num;
    return -1;
}
int photon_quic_fill_connection_id(ngtcp2_cid *cid, uint8_t *token, size_t cidlen, uint8_t shard) {
    (void)cid; (void)token; (void)cidlen; (void)shard;
    return -1;
}
SSL *photon_quic_conn_ssl(photon_quic_conn *conn) { (void)conn; return NULL; }
void photon_quic_conn_alpn(photon_quic_conn *conn, const unsigned char **data, unsigned int *length) {
    (void)conn;
    *data = NULL;
    *length = 0;
}
void photon_quic_conn_free(photon_quic_conn *conn) { (void)conn; }
#endif

// MARK: UDP

#if defined(__APPLE__) && !defined(IPV6_RECVPKTINFO)
// Darwin declares the RFC 3542 options only with __APPLE_USE_RFC_3542, which a module-built
// <netinet6/in6.h> never sees: the values from that header (#0186).
#undef IPV6_PKTINFO
#define IPV6_RECVPKTINFO 61
#define IPV6_PKTINFO 46
#endif

int photon_udp_enable_pktinfo(int fd, int family) {
    int on = 1;
    int rv = 0;
    if (family == AF_INET6) {
        rv = setsockopt(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO, &on, sizeof on);
        (void)setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &on, sizeof on);   // IPv4-mapped (dual-stack)
    } else {
        rv = setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &on, sizeof on);
    }
    return rv;
}

ssize_t photon_udp_recv(int fd, uint8_t *buffer, size_t length,
                        struct sockaddr_storage *remote, socklen_t *remote_length,
                        struct sockaddr_storage *local, socklen_t *local_length, uint16_t local_port) {
    struct iovec iov = {.iov_base = buffer, .iov_len = length};
    union {
        char buffer[CMSG_SPACE(sizeof(struct in6_pktinfo)) + CMSG_SPACE(sizeof(struct in_pktinfo))];
        struct cmsghdr align;
    } control;
    struct msghdr msg;
    memset(&msg, 0, sizeof msg);
    msg.msg_name = remote;
    msg.msg_namelen = sizeof *remote;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.buffer;
    msg.msg_controllen = sizeof control.buffer;
    ssize_t n = recvmsg(fd, &msg, MSG_DONTWAIT);
    if (n < 0) return n;
    *remote_length = msg.msg_namelen;

    int found = 0;
    memset(local, 0, sizeof *local);
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c != NULL; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == IPPROTO_IPV6 && c->cmsg_type == IPV6_PKTINFO) {
            struct in6_pktinfo info;
            memcpy(&info, CMSG_DATA(c), sizeof info);
            struct sockaddr_in6 *a = (struct sockaddr_in6 *)local;
            a->sin6_family = AF_INET6;
            a->sin6_addr = info.ipi6_addr;
            a->sin6_port = htons(local_port);
            *local_length = sizeof *a;
            found = 1;
        } else if (c->cmsg_level == IPPROTO_IP && c->cmsg_type == IP_PKTINFO && !found) {
            struct in_pktinfo info;
            memcpy(&info, CMSG_DATA(c), sizeof info);
            if (remote->ss_family == AF_INET6) {   // IPv4-mapped on a dual-stack socket
                struct sockaddr_in6 *a = (struct sockaddr_in6 *)local;
                a->sin6_family = AF_INET6;
                a->sin6_addr.s6_addr[10] = 0xff;
                a->sin6_addr.s6_addr[11] = 0xff;
                memcpy(&a->sin6_addr.s6_addr[12], &info.ipi_addr, 4);
                a->sin6_port = htons(local_port);
                *local_length = sizeof *a;
            } else {
                struct sockaddr_in *a = (struct sockaddr_in *)local;
                a->sin_family = AF_INET;
                a->sin_addr = info.ipi_addr;
                a->sin_port = htons(local_port);
                *local_length = sizeof *a;
            }
            found = 1;
        }
    }
    if (!found) {
        *local_length = sizeof *local;
        if (getsockname(fd, (struct sockaddr *)local, local_length) != 0) return -1;
    }
    return n;
}

ssize_t photon_udp_send(int fd, const uint8_t *buffer, size_t length,
                        const struct sockaddr *remote, socklen_t remote_length,
                        const struct sockaddr *local, socklen_t local_length) {
    struct iovec iov = {.iov_base = (void *)buffer, .iov_len = length};
    union {
        char buffer[CMSG_SPACE(sizeof(struct in6_pktinfo))];
        struct cmsghdr align;
    } control;
    struct msghdr msg;
    memset(&msg, 0, sizeof msg);
    memset(&control, 0, sizeof control);
    msg.msg_name = (void *)remote;
    msg.msg_namelen = remote_length;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    if (local != NULL && local_length > 0) {
        if (local->sa_family == AF_INET6) {
            const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)local;
            if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) {
                msg.msg_control = control.buffer;
                msg.msg_controllen = CMSG_SPACE(sizeof(struct in_pktinfo));
                struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
                c->cmsg_level = IPPROTO_IP;
                c->cmsg_type = IP_PKTINFO;
                c->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
                struct in_pktinfo info;
                memset(&info, 0, sizeof info);
                memcpy(&info.ipi_spec_dst, &a->sin6_addr.s6_addr[12], 4);
                memcpy(CMSG_DATA(c), &info, sizeof info);
            } else if (!IN6_IS_ADDR_UNSPECIFIED(&a->sin6_addr)) {
                msg.msg_control = control.buffer;
                msg.msg_controllen = CMSG_SPACE(sizeof(struct in6_pktinfo));
                struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
                c->cmsg_level = IPPROTO_IPV6;
                c->cmsg_type = IPV6_PKTINFO;
                c->cmsg_len = CMSG_LEN(sizeof(struct in6_pktinfo));
                struct in6_pktinfo info;
                memset(&info, 0, sizeof info);
                info.ipi6_addr = a->sin6_addr;
                memcpy(CMSG_DATA(c), &info, sizeof info);
            }
        } else if (local->sa_family == AF_INET) {
            const struct sockaddr_in *a = (const struct sockaddr_in *)local;
            if (a->sin_addr.s_addr != htonl(INADDR_ANY)) {
                msg.msg_control = control.buffer;
                msg.msg_controllen = CMSG_SPACE(sizeof(struct in_pktinfo));
                struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
                c->cmsg_level = IPPROTO_IP;
                c->cmsg_type = IP_PKTINFO;
                c->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
                struct in_pktinfo info;
                memset(&info, 0, sizeof info);
                info.ipi_spec_dst = a->sin_addr;
                memcpy(CMSG_DATA(c), &info, sizeof info);
            }
        }
    }
    return sendmsg(fd, &msg, MSG_DONTWAIT);
}
// MARK: Connected UDP sockets (macOS, #0214)

#if defined(__APPLE__)
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>

int photon_sockaddr_equal(const struct sockaddr *a, const struct sockaddr *b);

/// `address` as an AF_INET address when it is IPv4-mapped IPv6, else unchanged.
static socklen_t photon_unmap(const struct sockaddr *address, socklen_t length, struct sockaddr_storage *out) {
    if (address->sa_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)address;
        if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) {
            struct sockaddr_in *v4 = (struct sockaddr_in *)out;
            memset(v4, 0, sizeof *v4);
            v4->sin_len = sizeof *v4;
            v4->sin_family = AF_INET;
            v4->sin_port = a->sin6_port;
            memcpy(&v4->sin_addr, &a->sin6_addr.s6_addr[12], 4);
            return sizeof *v4;
        }
    }
    memcpy(out, address, length);
    return length;
}

int photon_udp_connected_socket(const struct sockaddr *local, socklen_t local_length,
                                const struct sockaddr *remote, socklen_t remote_length) {
    struct sockaddr_storage l, r;
    socklen_t ll = photon_unmap(local, local_length, &l);
    socklen_t rl = photon_unmap(remote, remote_length, &r);
    if (l.ss_family != r.ss_family) { errno = EAFNOSUPPORT; return -1; }
    if (l.ss_family == AF_INET) ((struct sockaddr_in *)&l)->sin_len = sizeof(struct sockaddr_in);
    if (l.ss_family == AF_INET6) ((struct sockaddr_in6 *)&l)->sin6_len = sizeof(struct sockaddr_in6);
    int fd = socket(l.ss_family, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int on = 1;
    // Bound and connected in one call (#0219): between a separate bind() and connect() the
    // socket is the newest unconnected one on the port, and Darwin queues every other new
    // client's datagrams on it. connectx() binds and connects under the socket's lock, which
    // leaves that window a few instructions wide instead of a system call (or a preemption).
    sa_endpoints_t endpoints;
    memset(&endpoints, 0, sizeof endpoints);
    endpoints.sae_srcaddr = (struct sockaddr *)&l;
    endpoints.sae_srcaddrlen = ll;
    endpoints.sae_dstaddr = (struct sockaddr *)&r;
    endpoints.sae_dstaddrlen = rl;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || ioctl(fd, FIONBIO, &on) != 0 ||
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on) != 0 ||
        // A send that fails with EPIPE must not raise SIGPIPE, which ends the process unless
        // something else ignores it (#0237: sends to a LAN client fail so when macOS's Local
        // Network privacy has not allowed the process).
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0 ||
        connectx(fd, &endpoints, SAE_ASSOCID_ANY, 0, NULL, 0, NULL, NULL) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

int photon_udp_reconnect(int fd, const struct sockaddr *local, socklen_t local_length,
                         const struct sockaddr *remote, socklen_t remote_length) {
    struct sockaddr_storage l, r, bound;
    photon_unmap(local, local_length, &l);
    socklen_t rl = photon_unmap(remote, remote_length, &r);
    socklen_t bl = sizeof bound;
    if (getsockname(fd, (struct sockaddr *)&bound, &bl) != 0) return -1;
    if (bound.ss_family != r.ss_family || l.ss_family != r.ss_family) { errno = EAFNOSUPPORT; return -1; }
    int pending = 0;
    socklen_t pl = sizeof pending;
    (void)getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &pl);   // an ICMP error from its last peer
    if (connect(fd, (struct sockaddr *)&r, rl) != 0) return -1;
    bl = sizeof bound;
    // The kernel picks the source address by route; a host with several addresses may pick
    // another than the one the client sent to.
    if (getsockname(fd, (struct sockaddr *)&bound, &bl) != 0 ||
        !photon_sockaddr_equal((const struct sockaddr *)&bound, (const struct sockaddr *)&l)) {
        errno = EADDRNOTAVAIL;
        return -2;
    }
    return 0;
}

int photon_udp_set_pktinfo(int fd, int on) {
    struct sockaddr_storage bound;
    socklen_t bl = sizeof bound;
    if (getsockname(fd, (struct sockaddr *)&bound, &bl) != 0) return -1;
    if (bound.ss_family == AF_INET6) return setsockopt(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO, &on, sizeof on);
    return setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &on, sizeof on);
}

ssize_t photon_udp_recv_connected(int fd, uint8_t *buffer, size_t length, const struct sockaddr_storage *peer,
                                  struct sockaddr_storage *from, socklen_t *from_length,
                                  struct sockaddr_storage *to, socklen_t *to_length, uint16_t local_port) {
    struct sockaddr_storage source;
    struct iovec iov = {.iov_base = buffer, .iov_len = length};
    union {
        char buffer[CMSG_SPACE(sizeof(struct in6_pktinfo)) + CMSG_SPACE(sizeof(struct in_pktinfo))];
        struct cmsghdr align;
    } control;
    struct msghdr msg;
    memset(&msg, 0, sizeof msg);
    msg.msg_name = &source;
    msg.msg_namelen = sizeof source;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.buffer;
    msg.msg_controllen = sizeof control.buffer;
    ssize_t n = recvmsg(fd, &msg, MSG_DONTWAIT);
    if (n < 0) return n;
    socklen_t source_length = msg.msg_namelen;
    *to_length = 0;
    struct sockaddr_storage unmapped_peer;
    photon_unmap((const struct sockaddr *)peer, sizeof *peer, &unmapped_peer);
    if (source_length == 0 || photon_sockaddr_equal((const struct sockaddr *)&source, (const struct sockaddr *)&unmapped_peer)) {
        *from_length = 0;   // from the peer
        return n;
    }
    // From another sender (#0230): the address it was sent to, when the kernel gave it. A
    // disconnected socket is bound to the wildcard address, so its own address says nothing.
    memset(to, 0, sizeof *to);
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c != NULL; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == IPPROTO_IPV6 && c->cmsg_type == IPV6_PKTINFO) {
            struct in6_pktinfo info;
            memcpy(&info, CMSG_DATA(c), sizeof info);
            struct sockaddr_in6 *a = (struct sockaddr_in6 *)to;
            a->sin6_len = sizeof *a;
            a->sin6_family = AF_INET6;
            a->sin6_addr = info.ipi6_addr;
            a->sin6_port = htons(local_port);
            *to_length = sizeof *a;
        } else if (c->cmsg_level == IPPROTO_IP && c->cmsg_type == IP_PKTINFO) {
            struct in_pktinfo info;
            memcpy(&info, CMSG_DATA(c), sizeof info);
            if (peer->ss_family == AF_INET6) {   // the path's addresses are IPv4-mapped
                struct sockaddr_in6 *a = (struct sockaddr_in6 *)to;
                a->sin6_len = sizeof *a;
                a->sin6_family = AF_INET6;
                a->sin6_addr.s6_addr[10] = 0xff;
                a->sin6_addr.s6_addr[11] = 0xff;
                memcpy(&a->sin6_addr.s6_addr[12], &info.ipi_addr, 4);
                a->sin6_port = htons(local_port);
                *to_length = sizeof *a;
            } else {
                struct sockaddr_in *a = (struct sockaddr_in *)to;
                a->sin_len = sizeof *a;
                a->sin_family = AF_INET;
                a->sin_addr = info.ipi_addr;
                a->sin_port = htons(local_port);
                *to_length = sizeof *a;
            }
        }
    }
    // Queued between bind() and connect(), when the socket briefly matched every sender.
    if (peer->ss_family == AF_INET6 && source.ss_family == AF_INET) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)&source;
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)from;
        memset(v6, 0, sizeof *v6);
        v6->sin6_len = sizeof *v6;
        v6->sin6_family = AF_INET6;
        v6->sin6_port = v4->sin_port;
        v6->sin6_addr.s6_addr[10] = 0xff;
        v6->sin6_addr.s6_addr[11] = 0xff;
        memcpy(&v6->sin6_addr.s6_addr[12], &v4->sin_addr, 4);
        *from_length = sizeof *v6;
    } else {
        memcpy(from, &source, source_length);
        *from_length = source_length;
    }
    return n;
}
#endif

int photon_sockaddr_equal(const struct sockaddr *a, const struct sockaddr *b) {
    if (a->sa_family != b->sa_family) return 0;
    if (a->sa_family == AF_INET) {
        const struct sockaddr_in *x = (const struct sockaddr_in *)a, *y = (const struct sockaddr_in *)b;
        return x->sin_port == y->sin_port && x->sin_addr.s_addr == y->sin_addr.s_addr;
    }
    if (a->sa_family == AF_INET6) {
        const struct sockaddr_in6 *x = (const struct sockaddr_in6 *)a, *y = (const struct sockaddr_in6 *)b;
        return x->sin6_port == y->sin6_port && memcmp(&x->sin6_addr, &y->sin6_addr, sizeof x->sin6_addr) == 0;
    }
    return 0;
}
#endif
