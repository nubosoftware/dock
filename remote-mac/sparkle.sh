# Sourced by build.sh and appcast.sh, from remote-mac. The official build of Sparkle, which finds and installs updates.
SPARKLE_VERSION=2.11.2
SPARKLE_SHA=5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528
SPARKLE="$(pwd)/build/sparkle-$SPARKLE_VERSION"
if [ ! -d "$SPARKLE" ]; then
  T=$(mktemp -d)
  curl -fsSL -o "$T/s.tar.xz" "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
  echo "$SPARKLE_SHA  $T/s.tar.xz" | shasum -a 256 -c - >/dev/null || { echo "error: the download of Sparkle $SPARKLE_VERSION is not the expected file"; exit 1; }
  mkdir -p "$T/x" build && tar -xJf "$T/s.tar.xz" -C "$T/x" && mv "$T/x" "$SPARKLE"
  rm -rf "$T"
fi
