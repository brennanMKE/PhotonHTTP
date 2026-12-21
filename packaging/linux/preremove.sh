#!/bin/sh
# Stop and disable the service when the package is removed (not on an upgrade).
# deb passes "remove"/"purge"; rpm passes the number of versions left (0 on removal).
set -e
case "$1" in
    remove|purge|0)
        if [ -d /run/systemd/system ]; then
            systemctl disable --now photon >/dev/null 2>&1 || true
        fi ;;
esac
exit 0
