#!/bin/bash
# Prints the Homebrew formula for a release (#0253), from dist/VERSION/SHA256SUMS:
#
#   scripts/release/homebrew-formula.sh VERSION > ../homebrew-tap/Formula/photon.rb
#
# The formula installs the release binary (macOS universal, Linux x86_64/aarch64). On Linux the
# binary uses the system's glibc 2.38+, libcurl and zlib, not Homebrew's.
set -euo pipefail
cd "$(dirname "$0")/../.."
VERSION="${1:?usage: $0 VERSION}"
SUMS="dist/$VERSION/SHA256SUMS"
[ -f "$SUMS" ] || { echo "$SUMS not found: run scripts/release/build-artifacts.sh $VERSION" >&2; exit 1; }
sum() { awk -v f="photon-$VERSION-$1.tar.gz" '$2 == f {print $1}' "$SUMS"; }
MAC=$(sum macos-universal); X86=$(sum linux-x86_64); ARM=$(sum linux-aarch64)
[ -n "$MAC" ] && [ -n "$X86" ] && [ -n "$ARM" ] || { echo "a tarball is missing from $SUMS" >&2; exit 1; }
BASE="https://github.com/brennanMKE/PhotonHTTP/releases/download/$VERSION"
cat <<RUBY
class Photon < Formula
  desc "Web server for static sites and reverse proxying, with HTTP/1.1, HTTP/2 and HTTP/3"
  homepage "https://photon-http.sstools.co"
  version "$VERSION"
  license "MIT"

  on_macos do
    depends_on macos: :sequoia
    url "$BASE/photon-$VERSION-macos-universal.tar.gz"
    sha256 "$MAC"
  end

  on_linux do
    on_intel do
      url "$BASE/photon-$VERSION-linux-x86_64.tar.gz"
      sha256 "$X86"
    end
    on_arm do
      url "$BASE/photon-$VERSION-linux-aarch64.tar.gz"
      sha256 "$ARM"
    end
  end

  def install
    bin.install "photon"
    doc.install "README.md"
    # The config \`brew services\` runs (#0263). Homebrew keeps an edited one on upgrade.
    (buildpath/"http-config.json").write <<~JSON
      {
        "host": "127.0.0.1",
        "port": 8080,
        "root": "#{var}/www/photon",
        "statusFile": "#{var}/run/photon/status.json"
      }
    JSON
    (etc/"photon").install "http-config.json"
    (var/"log").mkpath
    site = var/"www/photon"
    unless site.exist?
      site.mkpath
      (site/"index.html").write "<!DOCTYPE html>\n<title>photon</title>\n<h1>photon is running</h1>\n"
    end
  end

  service do
    run [opt_bin/"photon", "--config", etc/"photon/http-config.json"]
    keep_alive successful_exit: false
    log_path var/"log/photon.log"
    error_log_path var/"log/photon.log"
  end

  def caveats
    <<~EOS
      \`brew services start photon\` serves #{var}/www/photon on http://127.0.0.1:8080
      with the config #{etc}/photon/http-config.json
    EOS
  end

  test do
    assert_equal "photon #{version}", shell_output("#{bin}/photon --version").strip
    (testpath/"site/index.html").write "hello from photon\n"
    port = free_port
    pid = spawn bin/"photon", "serve", testpath/"site", "--port", port.to_s
    begin
      sleep 2
      assert_equal "hello from photon\n", shell_output("curl -fsS http://127.0.0.1:#{port}/")
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end
end
RUBY
