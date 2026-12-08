#!/bin/sh
# Publishes a GitHub release of raymarch-transcribe (arm64 binary) and points the Homebrew tap's formula at it.
#   scripts/release.sh 0.1.0
# Needs a clean, pushed master and the gh CLI.
set -eu
cd "$(dirname "$0")/.."

VERSION=${1:?usage: scripts/release.sh VERSION}
REPO=${REPO:-SylvanFranklin/raymarch-transcribe}
TAP=${TAP:-SylvanFranklin/homebrew-raymarch}
[ -z "$(git status --porcelain)" ] || { echo "release: commit your changes first" >&2; exit 1; }
git push -q origin HEAD

swift build -c release --arch arm64
BIN=$(swift build -c release --arch arm64 --show-bin-path)
OUT=.build/release-dist
TAR="$OUT/raymarch-transcribe-$VERSION-arm64.tar.gz"
rm -rf "$OUT" && mkdir -p "$OUT"
cp "$BIN/raymarch-transcribe" "$OUT/"
codesign -f -s - "$OUT/raymarch-transcribe"
tar -C "$OUT" -czf "$TAR" raymarch-transcribe
SHA=$(shasum -a 256 "$TAR" | cut -d' ' -f1)

gh release create "v$VERSION" "$TAR" --repo "$REPO" --target "$(git rev-parse HEAD)" \
  --title "raymarch-transcribe $VERSION" \
  --notes "brew install sylvanfranklin/raymarch/raymarch-transcribe"

# Write the formula for the new release.
WORK=$(mktemp -d)
gh repo clone "$TAP" "$WORK" -- -q
mkdir -p "$WORK/Formula"
cat > "$WORK/Formula/raymarch-transcribe.rb" <<EOF
class RaymarchTranscribe < Formula
  desc "On-device speech to text for Raymarch with Phonon-2 and NVIDIA Parakeet TDT v3"
  homepage "https://github.com/$REPO"
  url "https://github.com/$REPO/releases/download/v$VERSION/raymarch-transcribe-$VERSION-arm64.tar.gz"
  version "$VERSION"
  sha256 "$SHA"

  livecheck do
    url :homepage
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :sonoma

  def install
    bin.install "raymarch-transcribe"
  end

  test do
    assert_match "raymarch-transcribe", shell_output("#{bin}/raymarch-transcribe path")
  end
end
EOF
git -C "$WORK" add Formula/raymarch-transcribe.rb
git -C "$WORK" commit -qm "raymarch-transcribe $VERSION"
git -C "$WORK" push -q
rm -rf "$WORK"
echo "released $VERSION ($SHA)"
