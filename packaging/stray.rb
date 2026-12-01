# Homebrew Cask formula. Not submitted to homebrew/cask yet.
#
#   brew install --cask stray
#
# NOTE: `version` and `sha256` are REWRITTEN BY scripts/release.sh from the package
# that was actually built. Do not edit them by hand: the version in this file drifted
# from App/Info.plist once and the formula pointed at a release that never existed.
# CFBundleShortVersionString is the source of truth.
cask "stray" do
  version "0.3.0"
  sha256 "cfdcfe0b22f2fdea87d211a0b2f27ab254185d8f3f335d61a0970038ccdf1f4d"

  url "https://github.com/rektor-jg/stray-macos-app/releases/download/v#{version}/Stray-#{version}.dmg"
  name "Stray"
  desc "Menu-bar app that catches processes and artifacts left behind by AI agents"
  homepage "https://github.com/rektor-jg/stray-macos-app"

  depends_on macos: ">= :sonoma"

  app "Stray.app"

  zap trash: [
    "~/Library/Application Support/Stray",
    "~/Library/Preferences/app.stray.menubar.plist",
  ]
end
