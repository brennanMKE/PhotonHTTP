# The demo on haley

haley is a Raspberry Pi Zero 2 W (aarch64, Debian 13, 512 MB) on the tailnet. Unlike yoyo,
Photon there is the PhotonHTTP `.deb` package: `/usr/bin/photon` and the `photon` systemd
service, configured by `/etc/photon/http-config.json` (this folder's copy). It serves the demo
on the tailnet address only, port 80: http://haley.sawfish-byzantine.ts.net/

| | |
|---|---|
| Service | `photon` (system unit, user `photon`), plus `/etc/systemd/system/photon.service.d/tailnet.conf` so it starts after `tailscaled` |
| Config | `/etc/photon/http-config.json`; `/etc/photon/users.htpasswd` holds the demo account (see ../README.md) |
| Site | `/srv/photon`, owned by `pi`, uploaded by `../deploy.sh --target haley` |
| Status | `photon status --config /etc/photon/http-config.json` |

Other services on haley (Ranger Radio on :8765, node_exporter on :9100) belong to Homelab: keep
load tests light. The pages cap a browser run at 20,000 requests and 32 in flight there.

Change the config: edit this file, copy it to haley, `sudo photon check --config
/etc/photon/http-config.json`, then `sudo systemctl reload photon` (or `sudo photon restart
--config /etc/photon/http-config.json` for listener keys).
