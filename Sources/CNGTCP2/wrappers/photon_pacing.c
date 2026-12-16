// PhotonHTTP's glue that needs the vendored connection's internals (#0222). Kept by
// scripts/linux/vendor-ngtcp2.sh (photon_*.c).
#include "photon_ngtcp2_config.h"
#if PHOTON_NGTCP2_ENABLED
#include "ngtcp2_conn.h"
#include <ngtcp2/ngtcp2.h>

ngtcp2_tstamp photon_conn_flushed(ngtcp2_conn *conn, ngtcp2_tstamp ts, int held_back) {
    // Pacing held this flush's packets back if its timer from an earlier flush has not passed
    // (a send it allows clears the timer: conn_pacing_pkt_tx_allowed).
    int paced = conn->tx.pacing.next_ts != UINT64_MAX && conn->tx.pacing.next_ts > ts;
    ngtcp2_conn_update_pkt_tx_time(conn, ts);
    ngtcp2_tstamp pacing = conn->tx.pacing.next_ts;
    if (paced || held_back || pacing == UINT64_MAX) return ngtcp2_conn_get_expiry(conn);
    // Nothing waits for the pacing timer: the next expiry without it. The timer itself stays,
    // so a packet written before it passes still waits for it, and that flush keeps it.
    conn->tx.pacing.next_ts = UINT64_MAX;
    ngtcp2_tstamp expiry = ngtcp2_conn_get_expiry(conn);
    conn->tx.pacing.next_ts = pacing;
    return expiry;
}
#endif
