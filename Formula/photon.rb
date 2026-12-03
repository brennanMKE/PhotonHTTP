# Homebrew formula for the `photon` web server. This repository is its own tap:
#
#   brew tap brennanMKE/photonhttp https://github.com/brennanMKE/PhotonHTTP
#   brew install --HEAD brennanMKE/photonhttp/photon
#
# HEAD only until the repository has a tagged release. Then add, above `head`:
#   url "https://github.com/brennanMKE/PhotonHTTP/archive/refs/tags/vX.Y.Z.tar.gz"
#   sha256 "..."
class Photon < Formula
  desc "Modular HTTP/1.1, HTTP/2 and HTTP/3 web server written in Swift"
  homepage "https://photon-http.sstools.co/"
  license "MIT"
  head "https://github.com/brennanMKE/PhotonHTTP.git", branch: "main"

  depends_on xcode: ["27.0", :build] # Swift 6.4
  depends_on macos: :sequoia

  def install
    # Homebrew already sandboxes the build; SwiftPM's own sandbox cannot nest inside it.
    system "swift", "build", "--disable-sandbox", "--configuration", "release",
           "--jobs", ENV.make_jobs.to_s, "--product", "photon"
    bin.install ".build/release/photon"
  end

  test do
    (testpath/"site/index.html").write "Hello from photon"
    port = free_port
    pid = spawn bin/"photon", "serve", testpath/"site", "--port", port.to_s
    begin
      output = shell_output("curl --silent --fail --retry 10 --retry-connrefused --retry-delay 1 " \
                            "http://127.0.0.1:#{port}/")
      assert_equal "Hello from photon", output
    ensure
      Process.kill "TERM", pid
      Process.wait pid
    end
  end
end
