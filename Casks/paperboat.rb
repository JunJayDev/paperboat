# Scripts/package.sh records the version and SHA-256 of the signed disk image.
cask "paperboat" do
  version "0.9.1"
  sha256 "aa8571bc316dbc2329cf7a76b1a9e0bbc565097155b463c5572a3752b123515b"

  url "https://github.com/JunJayDev/paperboat/releases/download/v#{version}/Paperboat-#{version}.dmg"
  name "Paperboat"
  desc "Use single windows of another computer as if they were local"
  homepage "https://github.com/JunJayDev/paperboat"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Paperboat.app"

  uninstall quit: [
    "com.whyeung.ferry",
    "com.whyeung.ferry.host",
  ]

  zap trash: [
    "~/Library/Application Support/Paperboat",
    "~/Library/Caches/Paperboat",
    "~/Library/Logs/Paperboat",
    "~/Library/Preferences/com.whyeung.ferry.host.plist",
    "~/Library/Preferences/com.whyeung.ferry.plist",
  ]
end
