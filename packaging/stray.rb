# Formuła Homebrew Cask.
# Do użycia dopiero, gdy repo będzie publiczne i powstanie pierwsze wydanie.
#
#   brew install --cask stray
#
# UWAGA: `version` i `sha256` są PODMIENIANE PRZEZ scripts/release.sh na podstawie
# paczki, która faktycznie powstała. Nie edytuj ich ręcznie — wersja w tym pliku
# rozjechała się już raz z App/Info.plist i formuła wskazywała na wydanie,
# którego nigdy nie było. Źródłem prawdy jest CFBundleShortVersionString.
cask "stray" do
  version "0.0.0"
  sha256 "PODMIENIANE_PRZEZ_release.sh"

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
