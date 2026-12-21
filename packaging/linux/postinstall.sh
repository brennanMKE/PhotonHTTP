#!/bin/sh
# PhotonHTTP package: create the photon user and the site folder. The service is not enabled
# on a fresh install; an upgrade restarts it if it was running.
set -e
if ! getent passwd photon >/dev/null 2>&1; then
    nologin=/usr/sbin/nologin; [ -x "$nologin" ] || nologin=/sbin/nologin
    useradd --system --user-group --home-dir /var/lib/photon --no-create-home --shell "$nologin" photon
fi
if [ ! -d /srv/photon ]; then
    mkdir -p /srv/photon
    cp /usr/share/photon/index.html /srv/photon/index.html
    chmod 755 /srv/photon; chmod 644 /srv/photon/index.html
fi
if [ -d /run/systemd/system ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl is-active --quiet photon; then
        systemctl restart photon || true
    elif ! systemctl is-enabled --quiet photon 2>/dev/null; then
        echo "PhotonHTTP is installed. Start it with: sudo systemctl enable --now photon"
        echo "It serves /srv/photon on port 80; the config is /etc/photon/http-config.json."
    fi
fi
exit 0
