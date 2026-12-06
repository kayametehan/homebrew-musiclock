cask "musiclock" do
  version "1.3.1"
  sha256 "b848848fb27e29049b67b124a8a4036f8aa2c75e9569c0a663dccf36cad465a0"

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
