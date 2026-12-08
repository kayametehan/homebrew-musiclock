cask "musiclock" do
  version "1.5.0"
  sha256 "091a2f1ac0aae1b4b7b0618f6ef6e5f9c0a86040296a0bf66e87347a86cbef65"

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
