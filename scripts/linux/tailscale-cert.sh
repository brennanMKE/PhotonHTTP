#!/bin/sh
# Keeps a Tailscale HTTPS certificate (Let's Encrypt, for MACHINE.TAILNET.ts.net) in place for
# Photon on a tailnet host, and reloads Photon when it changes.
#
#   sudo tailscale-cert.sh renew NAME DIR OWNER:GROUP RELOAD-COMMAND
#   sudo tailscale-cert.sh install NAME DIR OWNER:GROUP RELOAD-COMMAND
#
# renew   runs `tailscale cert` for NAME (Tailscale fetches a new certificate only when the
#         cached one nears expiry), and when the result differs from DIR/cert.pem, installs
#         DIR/cert.pem (644) and DIR/key.pem (640, OWNER:GROUP) in DIR (root:GROUP, 750, so
#         OWNER can't redirect what root writes there, #0273), then runs RELOAD-COMMAND (SIGHUP
#         reloads Photon's TLS files without a restart).
# install copies this script to /usr/local/sbin/photon-tailscale-cert and adds a systemd
#         service and a daily timer that run `renew` with the same arguments, then runs it once.
#
# Photon's config then names the files: "tls": {"identity": "DIR/cert.pem", "key": "DIR/key.pem"}.
# Needs HTTPS turned on for the tailnet (admin console, DNS). Certificate names are published
# in Certificate Transparency logs.
set -eu
ACTION="${1:-}"; NAME="${2:-}"; DIR="${3:-}"; OWNER="${4:-}"; RELOAD="${5:-}"
[ -n "$ACTION" ] && [ -n "$NAME" ] && [ -n "$DIR" ] && [ -n "$OWNER" ] && [ -n "$RELOAD" ] \
    || { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

case "$ACTION" in
renew)
    work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
    tailscale cert --cert-file "$work/cert.pem" --key-file "$work/key.pem" "$NAME" >/dev/null
    if [ -f "$DIR/cert.pem" ] && cmp -s "$work/cert.pem" "$DIR/cert.pem" && cmp -s "$work/key.pem" "$DIR/key.pem"; then
        exit 0
    fi
    [ ! -L "$DIR" ] || { echo "$DIR is a link; name the folder itself" >&2; exit 1; }
    mkdir -p "$DIR"; chown -h "root:${OWNER##*:}" "$DIR"; chmod 750 "$DIR"
    rm -f "$DIR/key.pem.new" "$DIR/cert.pem.new"
    install -o "${OWNER%%:*}" -g "${OWNER##*:}" -m 640 -T "$work/key.pem" "$DIR/key.pem.new"
    install -o "${OWNER%%:*}" -g "${OWNER##*:}" -m 644 -T "$work/cert.pem" "$DIR/cert.pem.new"
    mv -T "$DIR/key.pem.new" "$DIR/key.pem"; mv -T "$DIR/cert.pem.new" "$DIR/cert.pem"
    echo "installed a certificate for $NAME in $DIR ($(openssl x509 -in "$DIR/cert.pem" -noout -enddate 2>/dev/null || echo new))"
    sh -c "$RELOAD" || echo "reload command failed: $RELOAD" >&2
    ;;
install)
    install -m 755 "$0" /usr/local/sbin/photon-tailscale-cert
    q() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
    cat > /etc/systemd/system/photon-tailscale-cert.service <<UNIT
[Unit]
Description=Renew the Tailscale HTTPS certificate for Photon
After=tailscaled.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/photon-tailscale-cert renew $(q "$NAME") $(q "$DIR") $(q "$OWNER") $(q "$RELOAD")
UNIT
    cat > /etc/systemd/system/photon-tailscale-cert.timer <<UNIT
[Unit]
Description=Daily check of the Tailscale HTTPS certificate for Photon

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable --now photon-tailscale-cert.timer
    systemctl start photon-tailscale-cert.service
    ;;
*) echo "unknown action: $ACTION (renew or install)" >&2; exit 2 ;;
esac
