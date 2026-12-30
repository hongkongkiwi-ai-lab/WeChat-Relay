class WechatRelay < Formula
  desc "2-way HTTPS/WSS WeChat Relay server + MCP server for macOS"
  homepage "https://github.com/hongkongkiwi-ai-lab/WeChat-Relay"
  url "https://github.com/hongkongkiwi-ai-lab/WeChat-Relay.git", branch: "main"
  version "0.2.0"
  head "https://github.com/hongkongkiwi-ai-lab/WeChat-Relay.git", branch: "main"
  license "MIT"

  depends_on "rust" => :build
  depends_on :macos

  def install
    system "cargo", "build", "--release", "--workspace", "--locked"
    bin.install "target/release/wechat-relay"
    bin.install "target/release/wechat-mcp"
  end

  service do
    run [opt_bin/"wechat-relay", "--bind", "127.0.0.1:8765"]
    keep_alive true
    log_path var/"log/wechat-relay.log"
    error_log_path var/"log/wechat-relay.error.log"
  end

  def caveats
    <<~EOS
      Grant Accessibility & Screen Recording permissions to wechat-relay (or your terminal)
      in System Settings -> Privacy & Security.

      Updates are managed by Homebrew (run `brew upgrade wechat-relay`); `--auto-update` is
      intentionally omitted from the Homebrew service so Homebrew Cellar binaries are not overwritten.

      For VPN-less remote access from iOS/iPadOS/Web over HTTPS (stop `brew services` first if port 8765 is in use):
        wechat-relay --bind 0.0.0.0:8765 --tls --token "$(openssl rand -hex 24)"
      Or expose via Cloudflare Tunnel:
        cloudflared tunnel --url http://127.0.0.1:8765
    EOS
  end

  test do
    assert_match "wechat-relay", shell_output("#{bin}/wechat-relay --help")
    assert_match "wechat-mcp", shell_output("#{bin}/wechat-mcp --help")
  end
end
