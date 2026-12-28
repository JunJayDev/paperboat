# Scripts/package.sh records the version and SHA-256 of the signed disk image.
cask "paperboat" do
  version "0.8.0"
  sha256 "2aedd3187037d5ae2f876d57026b44fe711b23a762bb376a5cf8c8c516d81f7a"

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
