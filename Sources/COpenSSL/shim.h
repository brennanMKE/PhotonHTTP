// OpenSSL for the Linux TLS transport (M19 #0159). Wrappers for the macros Swift cannot call
// (SSL_CTX_set_min_proto_version, the STACK_OF helpers, …) and the ALPN selection callback.
#ifndef PHOTON_COPENSSL_SHIM_H
#define PHOTON_COPENSSL_SHIM_H

#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>
#include <openssl/bio.h>
#include <openssl/evp.h>

static inline int photon_ssl_set_min_version(SSL *ssl, int version) {
    return (int)SSL_set_min_proto_version(ssl, version);
}
static inline int photon_ssl_set_max_version(SSL *ssl, int version) {
    return (int)SSL_set_max_proto_version(ssl, version);
}
static inline long photon_ssl_ctx_set_mode(SSL_CTX *ctx, long mode) {
    return SSL_CTX_set_mode(ctx, mode);
}
static inline long photon_mode_partial_write(void) {
    return SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER | SSL_MODE_RELEASE_BUFFERS;
}
static inline uint64_t photon_options_server(void) {
    return SSL_OP_NO_RENEGOTIATION | SSL_OP_CIPHER_SERVER_PREFERENCE | SSL_OP_NO_COMPRESSION | SSL_OP_IGNORE_UNEXPECTED_EOF;
}
static inline int photon_tls12(void) { return TLS1_2_VERSION; }
static inline int photon_tls13(void) { return TLS1_3_VERSION; }

// Certificate chains.
static inline STACK_OF(X509) *photon_x509_stack_new(void) { return sk_X509_new_null(); }
static inline int photon_x509_stack_push(STACK_OF(X509) *stack, X509 *x509) { return sk_X509_push(stack, x509); }
static inline int photon_x509_stack_count(const STACK_OF(X509) *stack) { return stack ? sk_X509_num(stack) : 0; }
static inline X509 *photon_x509_stack_value(const STACK_OF(X509) *stack, int index) { return sk_X509_value(stack, index); }
static inline void photon_x509_stack_free(STACK_OF(X509) *stack) { sk_X509_pop_free(stack, X509_free); }

// ALPN: the server's tokens (wire format, in preference order) are attached to each SSL as
// ex_data 0; the server's order wins (SSL_select_next_proto). No overlap: no ALPN, which the
// server treats as HTTP/1.1.
typedef struct { const unsigned char *wire; unsigned int length; } photon_alpn_list;

static int photon_alpn_select(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                              const unsigned char *in, unsigned int inlen, void *arg) {
    (void)arg;
    const photon_alpn_list *list = (const photon_alpn_list *)SSL_get_ex_data(ssl, 0);
    if (list == NULL || list->length == 0) return SSL_TLSEXT_ERR_NOACK;
    unsigned char *selected = NULL;
    unsigned char selectedLength = 0;
    if (SSL_select_next_proto(&selected, &selectedLength, list->wire, list->length, in, inlen)
            != OPENSSL_NPN_NEGOTIATED) {
        return SSL_TLSEXT_ERR_NOACK;
    }
    *out = selected;
    *outlen = selectedLength;
    return SSL_TLSEXT_ERR_OK;
}
static inline void photon_ssl_ctx_enable_alpn(SSL_CTX *ctx) {
    SSL_CTX_set_alpn_select_cb(ctx, photon_alpn_select, NULL);
}
static inline int photon_ssl_set_alpn_list(SSL *ssl, const photon_alpn_list *list) {
    return SSL_set_ex_data(ssl, 0, (void *)list);
}

// Client certificates (mutual TLS, #0181): an ex_data slot on each SSL for the app's verifier.
static inline int photon_ssl_new_ex_index(void) {
    return SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL);
}

#endif
