cask "musiclock" do
  version "1.4.1"
  sha256 "0c660349669c1bb660b6726ef672adbf1cb1702b266ca2a412392a077b25dae8"

  url "https://github.com/kayametehan/homebrew-musiclock/releases/download/v#{version}/musiclock-#{version}.tar.gz"
  name "MusicLock"
  desc "Music player screen saver for Apple Music and Spotify"
  homepage "https://github.com/kayametehan/homebrew-musiclock"

  depends_on macos: :ventura

  binary "uninstall.sh", target: "musiclock-uninstall"

  preflight_steps do
    run "/bin/bash", args:           ["{{staged_path}}/build.sh"],
                     writable_paths: [
                       "Library/Screen Savers",
                       "Library/Application Support/MusicLock",
                       "Library/LaunchAgents",
                       "Library/Logs",
                     ],
                     writable_base:  :home,
                     network_access: true
  end
end
