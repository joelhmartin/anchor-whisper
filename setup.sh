#!/bin/bash
# Idempotent setup for the Hammerspoon dictation module. Safe to re-run.
set -euo pipefail
REPO="$(cd "$(dirname "$0")" && pwd)"
HS_DIR="$HOME/.hammerspoon"
MODEL_DIR="$HOME/.local/share/whisper"
WORK_DIR="$HOME/.local/share/dictate/work"
MODEL="${WHISPER_MODEL:-ggml-large-v3-turbo.bin}"

case "$MODEL" in
  ggml-large-v3-turbo.bin) EXPECTED_BYTES=1624555275 ;;
  ggml-small.en.bin)       EXPECTED_BYTES=487614201 ;;
  *) echo "Unknown model $MODEL; add its byte size to setup.sh" >&2; exit 1 ;;
esac

echo "== Homebrew packages"
for f in whisper-cpp sox lua; do
  brew list --formula "$f" >/dev/null 2>&1 || brew install "$f"
done
# Ask brew where it lives rather than assuming /opt/homebrew: Intel Macs use
# /usr/local, and the check would fail there on a perfectly good install.
# dictate_config.lua resolves the same binaries the same way at load.
BREW_PREFIX="$(brew --prefix)"
for bin in rec whisper-cli lua; do
  [ -x "$BREW_PREFIX/bin/$bin" ] || { echo "Missing $BREW_PREFIX/bin/$bin after install" >&2; exit 1; }
done

echo "== Whisper model ($MODEL)"
mkdir -p "$MODEL_DIR" "$WORK_DIR"
if [ ! -f "$MODEL_DIR/$MODEL" ] || [ "$(stat -f%z "$MODEL_DIR/$MODEL")" != "$EXPECTED_BYTES" ]; then
  curl -L --fail --progress-bar -o "$MODEL_DIR/$MODEL.part" \
    "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODEL"
  [ "$(stat -f%z "$MODEL_DIR/$MODEL.part")" = "$EXPECTED_BYTES" ] || { echo "Download size mismatch" >&2; exit 1; }
  mv "$MODEL_DIR/$MODEL.part" "$MODEL_DIR/$MODEL"
fi

echo "== Silero VAD model (whisper skips silence instead of hallucinating)"
VAD_MODEL=ggml-silero-v5.1.2.bin
VAD_BYTES=885098
if [ ! -f "$MODEL_DIR/$VAD_MODEL" ] || [ "$(stat -f%z "$MODEL_DIR/$VAD_MODEL")" != "$VAD_BYTES" ]; then
  curl -L --fail --progress-bar -o "$MODEL_DIR/$VAD_MODEL.part" \
    "https://huggingface.co/ggml-org/whisper-vad/resolve/main/$VAD_MODEL"
  [ "$(stat -f%z "$MODEL_DIR/$VAD_MODEL.part")" = "$VAD_BYTES" ] || { echo "VAD download size mismatch" >&2; exit 1; }
  mv "$MODEL_DIR/$VAD_MODEL.part" "$MODEL_DIR/$VAD_MODEL"
fi

echo "== Symlinks into $HS_DIR"
mkdir -p "$HS_DIR"
# Only what init.lua and the dictation skill load by name: dictate.lua puts the repo's
# hammerspoon/ dir on package.path, so its sibling modules need no symlink.
for f in paste.lua dictate_dictionary_store.lua dictate.lua; do
  ln -sfn "$REPO/hammerspoon/$f" "$HS_DIR/$f"
done

echo "== init.lua requires"
if ! grep -q 'require("dictate")' "$HS_DIR/init.lua" 2>/dev/null; then
  printf '\n-- Hold Control+Option to dictate. See anchor-whisper repo.\nrequire("dictate")\n' >> "$HS_DIR/init.lua"
fi

echo "== Dictionary"
if [ ! -f "$HS_DIR/dictate_dictionary.lua" ]; then
  cp "$REPO/hammerspoon/dictate_dictionary.example.lua" "$HS_DIR/dictate_dictionary.lua"
  echo "Created $HS_DIR/dictate_dictionary.lua from the example; edit it with your own terms."
fi

echo "== Cleanup backend .env"
if [ ! -f "$REPO/.env" ]; then
  cp "$REPO/scripts/env.example" "$REPO/.env"
  chmod 600 "$REPO/.env"
fi

echo "== Reload Hammerspoon"
touch "$HS_DIR/init.lua"   # the pathwatcher in init.lua reloads on change

cat <<MSG

Done. Permissions Hammerspoon needs:
  * Microphone: macOS will prompt the first time you hold Control+Option.
  * Accessibility: already granted if your date hotkeys paste.
Check the Hammerspoon console for "dictate: ready".
MSG
