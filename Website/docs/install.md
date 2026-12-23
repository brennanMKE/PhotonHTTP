# Install

Every [release](https://github.com/brennanMKE/PhotonHTTP/releases) has ready-made binaries
for macOS and Linux, so you don't need a Swift toolchain. Pick one of these:

| Method | Platforms | What you get |
|---|---|---|
| [Installer script](#installer-script) | macOS 15+, Linux x86_64/aarch64 | `photon` in `/usr/local/bin` |
| [Homebrew](#homebrew) | macOS, Linux | `photon` on Homebrew's `PATH`, updated by `brew upgrade` |
| [.deb or .rpm package](#debian-ubuntu-and-fedora-packages) | Ubuntu 24.04+, Debian 13+, Fedora 39+ | `/usr/bin/photon`, a systemd service, `/etc/photon/http-config.json` |
| [Release tarball](#release-tarballs) | macOS, Linux | the binary, to put anywhere |
| [From source](#from-source) | macOS, Linux | a build with the traits you choose |

Check the install with `photon --version`.

## Installer script

```bash
curl -fsSL https://photon-http.sstools.co/install.sh | bash
```

The installer downloads the binary for your machine from the latest GitHub release, checks it
against the release's `SHA256SUMS`, and installs it to `/usr/local/bin/photon`. Only the final
copy uses `sudo`, and only when `/usr/local/bin` is not writable; it says so and asks for your
password. It never edits your shell files. Pass options after `bash -s --`:

```bash
curl -fsSL https://photon-http.sstools.co/install.sh | bash -s -- --prefix ~/.local --version 0.1.1
```

| Option | Meaning |
|---|---|
| `--prefix DIR` | Install to `DIR/bin` instead of `/usr/local/bin`; a writable `DIR` (e.g. `~/.local`) needs no `sudo`. If `DIR/bin` is not on your `PATH`, the installer prints the `export` line to add |
| `--version VER` | The release to install (default: the latest). With `--source`, the git tag or branch to build (default `main`) |
| `--source` | Build from source with your Swift toolchain instead of downloading (macOS) |

Run it again to update. Uninstall with `sudo rm /usr/local/bin/photon`.

## Homebrew

```bash
brew install brennanMKE/tap/photon
```

The formula installs the release binary on macOS (Apple Silicon and Intel) and Linux. Update
with `brew upgrade photon`.

`brew services start photon` runs it in the background and at login. It serves
`$(brew --prefix)/var/www/photon` on <http://127.0.0.1:8080/>, set in
`$(brew --prefix)/etc/photon/http-config.json`; an upgrade keeps your edits. The log is
`$(brew --prefix)/var/log/photon.log`.

## Debian, Ubuntu and Fedora packages

Download the package for your architecture from the
[release page](https://github.com/brennanMKE/PhotonHTTP/releases/latest), then:

```bash
sudo apt install ./photon_0.1.1_amd64.deb      # Debian, Ubuntu (arm64: photon_0.1.1_arm64.deb)
sudo dnf install ./photon-0.1.1-1.x86_64.rpm   # Fedora (aarch64: photon-0.1.1-1.aarch64.rpm)
```

The package installs:

| Path | What |
|---|---|
| `/usr/bin/photon` | The server and its control commands |
| `/usr/lib/systemd/system/photon.service` | A systemd service running as the `photon` user, with only the right to bind ports below 1024 |
| `/etc/photon/http-config.json` | The config: `/srv/photon` on port 80, IPv4 and IPv6. An upgrade keeps your edits |
| `/srv/photon/index.html` | A welcome page, created only if `/srv/photon` does not exist |

The service is not started on install. Start it, and enable it at boot, with:

```bash
sudo systemctl enable --now photon
curl -I http://localhost/
```

After editing the config, check it, then reload or restart:

```bash
photon check --config /etc/photon/http-config.json          # with sudo, also compares with the running server
sudo photon status --config /etc/photon/http-config.json    # what runs now
sudo systemctl reload photon        # SIGHUP: config and TLS files
sudo photon restart --config /etc/photon/http-config.json   # keys that need a restart, without dropping connections
```

An upgrade restarts a running service. Removing the package stops and disables it, and leaves
`/etc/photon` and `/srv/photon` in place. For HTTPS, see [Running on Linux](https://photon-http.sstools.co/docs/linux.md#https-with-certbot)
or add `tls.acme` ([ACME](https://photon-http.sstools.co/docs/acme.md)).

The Linux binaries need glibc 2.38 or later and the system's libcurl, which the packages
depend on. For older distributions, [build from source](https://photon-http.sstools.co/docs/linux.md#two-ways-to-build).

## Release tarballs

Each release has `photon-VERSION-PLATFORM.tar.gz` for `macos-universal`, `linux-x86_64` and
`linux-aarch64`, and a `SHA256SUMS` file:

```bash
curl -fsSLO https://github.com/brennanMKE/PhotonHTTP/releases/download/0.1.1/photon-0.1.1-linux-x86_64.tar.gz
curl -fsSLO https://github.com/brennanMKE/PhotonHTTP/releases/download/0.1.1/SHA256SUMS
sha256sum --ignore-missing -c SHA256SUMS     # macOS: shasum -a 256 --ignore-missing -c SHA256SUMS
tar -xzf photon-0.1.1-linux-x86_64.tar.gz
sudo install -m 755 photon-0.1.1-linux-x86_64/photon /usr/local/bin/photon
```

The macOS binary runs on Apple Silicon and Intel. Downloaded with a browser, macOS may refuse
to open it until you remove the quarantine flag:
`xattr -d com.apple.quarantine photon` (`curl`, the installer and Homebrew don't set it).

## From source

```bash
git clone https://github.com/brennanMKE/PhotonHTTP.git && cd PhotonHTTP
swift build -c release --product photon      # macOS 15+, Swift 6.4
.build/release/photon --version
```

Build from source for the `NGTCP2` trait on macOS (Photon's own HTTP/3 engines, see
[HTTP/3](https://photon-http.sstools.co/docs/http3.md)), or for Linux distributions older than glibc 2.38 ([Running on Linux](https://photon-http.sstools.co/docs/linux.md)).
