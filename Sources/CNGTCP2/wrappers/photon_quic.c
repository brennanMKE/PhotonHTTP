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
#include <openssl/err.h>
#include <openssl/rand.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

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

SSL_CTX *photon_quic_ssl_ctx_new(SSL_CTX *identity, const unsigned char *alpn, unsigned int alpn_length) {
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
        SSL_free(conn->ssl);
    }
    if (conn->ossl != NULL) ngtcp2_crypto_ossl_ctx_del(conn->ossl);
    free(conn);
}

#else // OpenSSL older than 3.5: no QUIC TLS API

int photon_quic_global_init(void) { return -1; }
ngtcp2_tstamp photon_quic_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ngtcp2_tstamp)ts.tv_sec * NGTCP2_SECONDS + (ngtcp2_tstamp)ts.tv_nsec;
}
SSL_CTX *photon_quic_ssl_ctx_new(SSL_CTX *identity, const unsigned char *alpn, unsigned int alpn_length) {
    (void)identity; (void)alpn; (void)alpn_length;
    return NULL;
}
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
        connectx(fd, &endpoints, SAE_ASSOCID_ANY, 0, NULL, 0, NULL, NULL) != 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

ssize_t photon_udp_recv_connected(int fd, uint8_t *buffer, size_t length, const struct sockaddr_storage *peer,
                                  struct sockaddr_storage *from, socklen_t *from_length) {
    struct sockaddr_storage source;
    socklen_t source_length = sizeof source;
    ssize_t n = recvfrom(fd, buffer, length, MSG_DONTWAIT, (struct sockaddr *)&source, &source_length);
    if (n < 0) return n;
    struct sockaddr_storage unmapped_peer;
    photon_unmap((const struct sockaddr *)peer, sizeof *peer, &unmapped_peer);
    if (source_length == 0 || photon_sockaddr_equal((const struct sockaddr *)&source, (const struct sockaddr *)&unmapped_peer)) {
        *from_length = 0;   // from the peer
        return n;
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
