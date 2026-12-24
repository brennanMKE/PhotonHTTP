#!/bin/sh
# Installs a renewed ACME (Let's Encrypt) certificate for PhotonHTTP (#0146): converts the PEM
# full chain and private key to PKCS#12 with the legacy algorithms SecPKCS12Import accepts,
# checks the bundle, writes it atomically over the old one, then reloads the running server.
#
# One script, four callers (it reads whichever inputs are present):
#
#   certbot   --deploy-hook "/path/acme-deploy-hook.sh --config /srv/site/http-config.json"
#             reads $RENEWED_LINEAGE/fullchain.pem and $RENEWED_LINEAGE/privkey.pem
#   lego      --run-hook / --renew-hook "/path/acme-deploy-hook.sh --config …"
#             reads $LEGO_CERT_PATH (full chain) and $LEGO_CERT_KEY_PATH
#   acme.sh   --reloadcmd "/path/acme-deploy-hook.sh --cert FULLCHAIN --key KEY --config …"
#             (falls back to acme.sh's $CERT_FULLCHAIN_PATH and $CERT_KEY_PATH)
#   by hand   acme-deploy-hook.sh --cert fullchain.pem --key privkey.pem --out certs/site.p12
#
# Options:
#   --cert FILE          PEM full chain, leaf first (overrides the environment)
#   --key FILE           PEM private key
#   --out FILE           the .p12 to write; default: the config's "tls.identity"
#   --config FILE        the server's http-config.json: the default --out, the password
#                        variable ("tls.passwordEnv") and the server to reload
#   --password-env NAME  environment variable holding the PKCS#12 password; default: the
#                        config's "tls.passwordEnv", else SWS_P12_PASSWORD. The password is
#                        never taken from the command line.
#   --reload auto|always|never
#                        auto (default): run `photon reload --config FILE` unless the config
#                        has the file watcher on ("reload.watch", on by default), which picks
#                        the new file up by itself within "reload.interval"; nothing to reload
#                        without --config. always: reload even with the watcher on.
#   --photon PATH        the photon binary; default: $PHOTON, `photon` on PATH, /usr/local/bin/photon
#   --name NAME          friendly name stored in the bundle (default: photon)
#
# Exit status says which step failed; a failure before step 8 never touches the old file:
#   0 installed (and reloaded, or the reload was not needed)
#   2 usage error, or no certificate/key given and none in the environment
#   3 certificate or key file missing or unreadable
#   4 password variable not set or empty
#   5 openssl not found
#   6 PKCS#12 conversion failed (key does not match the certificate, bad PEM)
#   7 the new bundle does not load, holds the wrong certificate, or has a key macOS cannot load
#   8 writing the bundle into place failed (temporary file, chmod, mv)
#   9 photon reload failed (the new file is in place; the server keeps the old certificate)
#
# This script only runs openssl on files and signals the server through `photon reload`. It
# never touches the keychain or trust settings, and needs no sudo.
set -eu

PROG=acme-deploy-hook
say() { echo "$PROG: $*" >&2; }
fail() { code=$1; shift; say "error: $*"; exit "$code"; }
usage() {
  sed -n '/^# Options:/,/^#   --name/p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "${1:-2}"
}

CERT=""
KEY=""
OUT=""
CONFIG=""
PASSWORD_ENV=""
RELOAD=auto
PHOTON_BIN="${PHOTON:-}"
NAME=photon

while [ $# -gt 0 ]; do
  case "$1" in
    --cert|--key|--out|--config|--password-env|--reload|--photon|--name)
      [ $# -ge 2 ] || { say "missing value for $1"; usage; }
      case "$1" in
        --cert) CERT=$2 ;;
        --key) KEY=$2 ;;
        --out) OUT=$2 ;;
        --config) CONFIG=$2 ;;
        --password-env) PASSWORD_ENV=$2 ;;
        --reload) RELOAD=$2 ;;
        --photon) PHOTON_BIN=$2 ;;
        --name) NAME=$2 ;;
      esac
      shift 2 ;;
    -h|--help) usage 0 ;;
    *) say "unknown argument: $1"; usage ;;
  esac
done

case "$RELOAD" in auto|always|never) ;; *) say "--reload must be auto, always or never"; usage ;; esac

# Values from the config file. plutil reads JSON; a missing key prints nothing.
config_value() { plutil -extract "$1" raw -o - "$CONFIG" 2>/dev/null || true; }
config_type() { plutil -type "$1" "$CONFIG" 2>/dev/null || true; }
if [ -n "$CONFIG" ]; then
  [ -r "$CONFIG" ] || fail 2 "cannot read config $CONFIG"
  CONFIG_DIR=$(cd "$(dirname "$CONFIG")" && pwd)
  CONFIG="$CONFIG_DIR/$(basename "$CONFIG")"
fi

# 1. Inputs: arguments, then certbot, then lego, then acme.sh.
if [ -z "$CERT" ] && [ -z "$KEY" ]; then
  if [ -n "${RENEWED_LINEAGE:-}" ]; then
    CERT="$RENEWED_LINEAGE/fullchain.pem"; KEY="$RENEWED_LINEAGE/privkey.pem"
  elif [ -n "${LEGO_CERT_PATH:-}" ]; then
    CERT="$LEGO_CERT_PATH"; KEY="${LEGO_CERT_KEY_PATH:-}"
  elif [ -n "${CERT_FULLCHAIN_PATH:-}" ]; then
    CERT="$CERT_FULLCHAIN_PATH"; KEY="${CERT_KEY_PATH:-}"
  fi
fi
[ -n "$CERT" ] && [ -n "$KEY" ] || { say "no certificate and key: pass --cert and --key, or run as a certbot, lego or acme.sh hook"; usage; }
[ -r "$CERT" ] || fail 3 "cannot read certificate $CERT"
[ -r "$KEY" ] || fail 3 "cannot read private key $KEY"

if [ -z "$OUT" ] && [ -n "$CONFIG" ]; then
  identity=$(config_value tls.identity)
  if [ -n "$identity" ]; then
    case "$identity" in /*) OUT=$identity ;; *) OUT="$CONFIG_DIR/$identity" ;; esac
  fi
fi
[ -n "$OUT" ] || { say "no output: pass --out, or --config with a \"tls.identity\""; usage; }

# 2. Password: only ever from the environment.
if [ -z "$PASSWORD_ENV" ] && [ -n "$CONFIG" ]; then PASSWORD_ENV=$(config_value tls.passwordEnv); fi
[ -n "$PASSWORD_ENV" ] || PASSWORD_ENV=SWS_P12_PASSWORD
case "$PASSWORD_ENV" in
  [A-Za-z_]*) ;;
  *) fail 2 "invalid environment variable name: $PASSWORD_ENV" ;;
esac
case "$PASSWORD_ENV" in *[!A-Za-z0-9_]*) fail 2 "invalid environment variable name: $PASSWORD_ENV" ;; esac
[ -n "$(printenv "$PASSWORD_ENV" 2>/dev/null || true)" ] ||
  fail 4 "environment variable $PASSWORD_ENV (the PKCS#12 password) is not set or empty"

# 3. openssl: /usr/bin/openssl is LibreSSL; prefer Homebrew OpenSSL when it is installed.
if [ -z "${OPENSSL:-}" ]; then
  for candidate in /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl; do
    if [ -x "$candidate" ]; then OPENSSL=$candidate; break; fi
  done
  : "${OPENSSL:=$(command -v openssl || true)}"
fi
[ -n "$OPENSSL" ] && [ -x "$OPENSSL" ] || fail 5 "openssl not found (brew install openssl, or set OPENSSL=…)"

# 4. Convert into a private temporary file in the destination folder, so the final mv is a
#    rename on one file system.
OUT_DIR=$(dirname "$OUT")
[ -d "$OUT_DIR" ] || mkdir -p "$OUT_DIR" || fail 8 "cannot create $OUT_DIR"
umask 077
TMP=$(mktemp "$OUT_DIR/.$(basename "$OUT").XXXXXX") || fail 8 "cannot create a temporary file in $OUT_DIR"
trap 'rm -f "$TMP"' EXIT
trap 'exit 130' INT TERM HUP

# SecPKCS12Import does not reliably accept the OpenSSL 3+ default PKCS#12 encryption
# (AES-256-CBC + PBKDF2), so request the legacy-compatible algorithms explicitly.
if ! "$OPENSSL" pkcs12 -export -in "$CERT" -inkey "$KEY" -name "$NAME" -out "$TMP" \
     -passout "env:$PASSWORD_ENV" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1; then
  fail 6 "openssl pkcs12 -export failed for $CERT and $KEY (does the key match the certificate?)"
fi

# 5. Verify: the bundle decrypts with the password, and its leaf is the input's leaf.
leaf_in=$("$OPENSSL" x509 -in "$CERT" -noout -fingerprint -sha256 2>/dev/null) ||
  fail 7 "cannot read the leaf certificate of $CERT"
leaf_out=$("$OPENSSL" pkcs12 -in "$TMP" -passin "env:$PASSWORD_ENV" -nokeys -clcerts 2>/dev/null |
  "$OPENSSL" x509 -noout -fingerprint -sha256 2>/dev/null) || leaf_out=""
[ -n "$leaf_out" ] && [ "$leaf_in" = "$leaf_out" ] ||
  fail 7 "the new bundle does not load or does not hold the certificate of $CERT; $OUT is unchanged"
"$OPENSSL" pkcs12 -in "$TMP" -passin "env:$PASSWORD_ENV" -noout 2>/dev/null ||
  fail 7 "the new bundle does not verify (MAC or key decryption failed); $OUT is unchanged"
# LibreSSL (/usr/bin/openssl) drops the leading zero bytes of an EC private key, about 1 key in
# 256, and SecPKCS12Import then finds no identity in the bundle (#0283). Full lengths: P-256 32
# bytes, P-384 48, P-521 66. Prints nothing for an RSA key. The key only passes through pipes.
key_bytes=$("$OPENSSL" pkcs12 -in "$TMP" -passin "env:$PASSWORD_ENV" -nocerts -nodes 2>/dev/null |
  "$OPENSSL" ec -outform der 2>/dev/null | "$OPENSSL" asn1parse -inform der 2>/dev/null |
  sed -n 's/.* l= *\([0-9][0-9]*\) prim: OCTET STRING.*/\1/p' | head -n 1) || key_bytes=""
case "$key_bytes" in
  ""|32|48|66) ;;
  *) fail 7 "$OPENSSL shortened the private key, so macOS cannot load the new bundle; $OUT is unchanged. Install OpenSSL 3 (brew install openssl) or set OPENSSL=…, then run this again" ;;
esac

# 6. Into place: chmod first, then an atomic rename over the old file.
chmod 600 "$TMP" || fail 8 "chmod 600 $TMP failed"
mv -f "$TMP" "$OUT" || fail 8 "cannot move the new bundle to $OUT"
trap - EXIT
expiry=$("$OPENSSL" x509 -in "$CERT" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)
say "installed $OUT (certificate valid until ${expiry:-?})"

# 7. Reload the running server.
if [ "$RELOAD" = never ]; then
  say "reload skipped (--reload never)"
  exit 0
fi
if [ -z "$CONFIG" ]; then
  say "no --config: not reloading; send the server SIGHUP, or let its file watcher pick up $OUT"
  exit 0
fi
if [ "$RELOAD" = auto ]; then
  watch=true
  case "$(config_type reload)" in
    bool) watch=$(config_value reload) ;;
    dictionary) if [ "$(config_value reload.watch)" = false ]; then watch=false; fi ;;
  esac
  if [ "$watch" != false ]; then
    say "reload skipped: the server's file watcher (reload.watch) picks up $OUT by itself"
    exit 0
  fi
fi
if [ -z "$PHOTON_BIN" ]; then
  PHOTON_BIN=$(command -v photon || true)
  [ -n "$PHOTON_BIN" ] || PHOTON_BIN=/usr/local/bin/photon
fi
[ -x "$PHOTON_BIN" ] || fail 9 "photon not found ($PHOTON_BIN); $OUT is in place, reload the server by hand"
# `photon reload` checks the config (loading the new identity in memory), sends SIGHUP and
# reports the outcome the server records.
if ! "$PHOTON_BIN" reload --config "$CONFIG" >&2; then
  fail 9 "photon reload --config $CONFIG failed; $OUT is in place, the server keeps its current certificate"
fi
exit 0
