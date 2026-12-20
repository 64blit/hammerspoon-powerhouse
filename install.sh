#!/usr/bin/env bash
# ==============================================================================
# Hammerspoon Powerhouse — Installer
#
# Safe, idempotent setup script:
#   • Never overwrites existing ~/.hammerspoon/.env or local_init.lua
#   • Installs optional Homebrew CLI dependencies & builds native OCR helper
#   • Downloads the local Kokoro-82M speech model for offline Read Aloud
#
# Usage:
#   ./install.sh                  # interactive setup
#   ./install.sh --no-deps        # skip Homebrew / npm / Swift builds / model download
#   ./install.sh --no-tts         # skip the Kokoro speech model + Python runtime
#   ./install.sh --yes            # accept defaults non-interactively
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="$HOME/.hammerspoon"

INSTALL_DEPS=1
INSTALL_TTS=1
AUTO_YES=0

for arg in "$@"; do
    case "$arg" in
        --no-deps) INSTALL_DEPS=0 ;;
        --no-tts)  INSTALL_TTS=0 ;;
        -y|--yes)  AUTO_YES=1 ;;
        -h|--help)
            echo "Usage: ./install.sh [--yes] [--no-deps] [--no-tts]"
            exit 0
            ;;
    esac
done

confirm() {
    local prompt="$1"
    if [[ "$AUTO_YES" == "1" ]]; then
        return 0
    fi
    read -r -p "$prompt [Y/n] " reply
    [[ -z "$reply" || "$reply" =~ ^[Yy]$ ]]
}

# ------------------------------------------------------------------------------
# Local Kokoro-82M speech model (offline Read Aloud)
#
# Source: https://huggingface.co/onnx-community/Kokoro-82M-v1.0-ONNX at a pinned
# commit (the q8 ONNX export; Apache-2.0). Every file is checked against its
# size and SHA-256. Layout (read by kokoro_speak.py and text_to_speech.lua):
#   <KOKORO_TTS_DIR>/.venv/bin/python                 onnxruntime + espeak-ng
#   <KOKORO_TTS_DIR>/weights/Kokoro-82M-v1.0-ONNX/    config.json, tokenizer.json,
#                                                     onnx/model_quantized.onnx,
#                                                     voices/<voice>.bin
# ------------------------------------------------------------------------------
KOKORO_REPO="onnx-community/Kokoro-82M-v1.0-ONNX"
KOKORO_REVISION="1939ad2a8e416c0acfeecc08a694d14ef25f2231"
KOKORO_BASE_URL="https://huggingface.co/$KOKORO_REPO/resolve/$KOKORO_REVISION"
KOKORO_VOICE_BYTES=522240
KOKORO_PY_PACKAGES=("onnxruntime>=1.20.1" "numpy>=2.0.2" "phonemizer>=3.4.0" "espeakng-loader>=0.2.4")
# <path> <bytes> <sha256>
KOKORO_FILES="
config.json 44 df34b4f930b23447cd4dc410fabfb42eb3f24e803e6c3f97d618fb359380a36f
tokenizer.json 3497 77a02c8e164413299b4b4c403b14f8e0e1c1b727db4d46a09d6327b861060a34
onnx/model_quantized.onnx 92361116 fbae9257e1e05ffc727e951ef9b9c98418e6d79f1c9b6b13bd59f5c9028a1478
voices/bm_george.bin 522240 c4b235a4c1f2cd3b939fed08b899ce9385638b763f7b73a59616c4fc9bd6c9bc
voices/bf_emma.bin 522240 669fe0647f9dd04fcab92f1439a40eeb4c8b4ab1f82e4996fe3d918ce4a63b73
voices/am_michael.bin 522240 1d1f21dd8da39c30705cd4c75d039d265e9bc4a2a93ed09bc9e1b1225eb95ba1
voices/am_fenrir.bin 522240 c27989f741f7ee34d273a39d8a595cc0837d35f5ced9a29b7cc162614616df43
voices/af_heart.bin 522240 d583ccff3cdca2f7fae535cb998ac07e9fcb90f09737b9a41fa2734ec44a8f0b
voices/af_bella.bin 522240 f69d836209b78eb8c66e75e3cda491e26ea838a3674257e9d4e5703cbaf55c8b
"

# Read KEY from the process environment, else from ~/.hammerspoon/.env.
env_value() {
    local key="$1" val="${!1:-}"
    if [[ -z "$val" && -f "$TARGET_DIR/.env" ]]; then
        val="$(sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$key[[:space:]]*=[[:space:]]*//p" "$TARGET_DIR/.env" | tail -1)"
        val="${val%\"}"; val="${val#\"}"; val="${val%\'}"; val="${val#\'}"
    fi
    printf '%s' "$val"
}

file_bytes() { stat -f%z "$1" 2>/dev/null || echo 0; }
file_sha256() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }

# kokoro_fetch <relative path> <bytes> [sha256]: skip a file that is already
# correct, else download to a temp file, verify, then move it into place.
kokoro_fetch() {
    local rel="$1" bytes="$2" sha="${3:-}" dest="$KOKORO_MODEL_DIR/$1" tmp
    if [[ -f "$dest" && "$(file_bytes "$dest")" == "$bytes" ]] \
        && [[ -z "$sha" || "$(file_sha256 "$dest")" == "$sha" ]]; then
        echo "  ✓ $rel already installed"
        return 0
    fi
    mkdir -p "$(dirname "$dest")"
    tmp="$dest.download"
    echo "  → Downloading $rel ($(( (bytes + 1023) / 1024 )) KB)..."
    if ! curl -fL --silent --show-error --retry 3 --connect-timeout 20 -o "$tmp" "$KOKORO_BASE_URL/$rel"; then
        rm -f "$tmp"
        echo "  ⚠️  Download failed: $rel"
        return 1
    fi
    if [[ "$(file_bytes "$tmp")" != "$bytes" ]] || [[ -n "$sha" && "$(file_sha256 "$tmp")" != "$sha" ]]; then
        rm -f "$tmp"
        echo "  ⚠️  Size or SHA-256 mismatch: $rel (file discarded)"
        return 1
    fi
    mv -f "$tmp" "$dest"
}

kokoro_python_ready() {
    [[ -x "$KOKORO_DIR/.venv/bin/python" ]] \
        && "$KOKORO_DIR/.venv/bin/python" -c "import numpy, onnxruntime, phonemizer, espeakng_loader" >/dev/null 2>&1
}

kokoro_install_python() {
    if kokoro_python_ready; then
        echo "  ✓ Python runtime already installed"
        return 0
    fi
    echo "  → Creating Python runtime (onnxruntime, espeak-ng)..."
    if command -v uv >/dev/null 2>&1; then
        uv venv --quiet --allow-existing --python 3.12 "$KOKORO_DIR/.venv" \
            && uv pip install --quiet --python "$KOKORO_DIR/.venv/bin/python" "${KOKORO_PY_PACKAGES[@]}" \
            && kokoro_python_ready
    elif command -v python3 >/dev/null 2>&1 \
        && python3 -c 'import sys; sys.exit(0 if (3, 10) <= sys.version_info[:2] <= (3, 13) else 1)'; then
        python3 -m venv "$KOKORO_DIR/.venv" \
            && "$KOKORO_DIR/.venv/bin/python" -m pip install --quiet "${KOKORO_PY_PACKAGES[@]}" \
            && kokoro_python_ready
    else
        echo "  ⚠️  Needs uv (brew install uv) or Python 3.10–3.13"
        return 1
    fi
}

install_kokoro_tts() {
    KOKORO_DIR="$(env_value KOKORO_TTS_DIR)"
    KOKORO_DIR="${KOKORO_DIR/#\~/$HOME}"
    KOKORO_DIR="${KOKORO_DIR:-$TARGET_DIR/.kokoro}"
    if [[ -f "$KOKORO_DIR/engines.py" ]]; then
        echo "✅ Kokoro: custom MLX runtime at $KOKORO_DIR (left untouched)"
        return 0
    fi
    KOKORO_MODEL_DIR="$(env_value KOKORO_TTS_MODEL_DIR)"
    KOKORO_MODEL_DIR="${KOKORO_MODEL_DIR/#\~/$HOME}"
    KOKORO_MODEL_DIR="${KOKORO_MODEL_DIR:-$KOKORO_DIR/weights/Kokoro-82M-v1.0-ONNX}"

    echo "🗣️  Local Kokoro-82M speech model → $KOKORO_DIR"
    local failed=0 rel bytes sha voice
    while read -r rel bytes sha; do
        [[ -z "$rel" ]] && continue
        # Stop at the first failure: when offline, every other download fails too.
        kokoro_fetch "$rel" "$bytes" "$sha" || { failed=1; break; }
    done <<< "$KOKORO_FILES"

    # A voice set in .env that is not in the pinned list (size check only).
    voice="$(env_value KOKORO_TTS_VOICE)"
    if [[ "$failed" == "0" && "$voice" =~ ^[a-z]{2}_[a-z0-9]+$ ]] \
        && ! grep -q "^voices/$voice.bin " <<< "$KOKORO_FILES"; then
        kokoro_fetch "voices/$voice.bin" "$KOKORO_VOICE_BYTES" || failed=1
    fi

    if [[ "$failed" == "0" ]]; then
        kokoro_install_python || failed=1
    fi

    if [[ "$failed" == "0" ]] \
        && "$KOKORO_DIR/.venv/bin/python" "$TARGET_DIR/kokoro_speak.py" --dir "$KOKORO_DIR" --check >/dev/null 2>&1; then
        echo "✅ Kokoro speech model ready (Read Aloud works offline)"
    else
        echo "⚠️  Kokoro setup incomplete (offline or a download failed)."
        echo "   Read Aloud falls back to OpenRouter / macOS say. Re-run ./install.sh to retry."
    fi
}

echo "⚡ Hammerspoon Powerhouse — Setup"
echo "=================================="

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "❌ This kit requires macOS."
    exit 1
fi

# 1. Check Hammerspoon.app
if [[ ! -d "/Applications/Hammerspoon.app" && ! -d "$HOME/Applications/Hammerspoon.app" ]]; then
    echo "⚠️  Hammerspoon.app not found in /Applications."
    if command -v brew >/dev/null 2>&1 && confirm "Install Hammerspoon via Homebrew?"; then
        brew install --cask hammerspoon
    else
        echo "   Download manually from https://www.hammerspoon.org/"
    fi
else
    echo "✅ Hammerspoon.app detected"
fi

# 2. Ensure kit is installed at ~/.hammerspoon
if [[ "$SCRIPT_DIR" != "$TARGET_DIR" ]]; then
    echo "📁 Script is running from: $SCRIPT_DIR"
    if [[ -e "$TARGET_DIR" && ! -L "$TARGET_DIR" ]]; then
        BACKUP_DIR="${TARGET_DIR}.backup.$(date +%Y%m%d-%H%M%S)"
        if confirm "Existing ~/.hammerspoon found. Back it up to $BACKUP_DIR and link this repo?"; then
            mv "$TARGET_DIR" "$BACKUP_DIR"
            ln -s "$SCRIPT_DIR" "$TARGET_DIR"
            echo "✅ Backed up previous config to $BACKUP_DIR and symlinked $TARGET_DIR -> $SCRIPT_DIR"
        else
            echo "ℹ️  Leaving ~/.hammerspoon untouched; configuring in $SCRIPT_DIR"
            TARGET_DIR="$SCRIPT_DIR"
        fi
    elif [[ ! -e "$TARGET_DIR" ]]; then
        if confirm "Symlink $TARGET_DIR -> $SCRIPT_DIR?"; then
            ln -s "$SCRIPT_DIR" "$TARGET_DIR"
            echo "✅ Symlinked $TARGET_DIR -> $SCRIPT_DIR"
        else
            TARGET_DIR="$SCRIPT_DIR"
        fi
    fi
fi

cd "$TARGET_DIR"

# 3. Provision config templates without overwriting existing files
if [[ ! -f "$TARGET_DIR/.env" ]]; then
    cp "$TARGET_DIR/.env.example" "$TARGET_DIR/.env"
    chmod 600 "$TARGET_DIR/.env"
    echo "✅ Created ~/.hammerspoon/.env from .env.example"
else
    echo "✅ Preserved existing ~/.hammerspoon/.env"
fi

if [[ ! -f "$TARGET_DIR/local_init.lua" ]]; then
    cp "$TARGET_DIR/local_init.example.lua" "$TARGET_DIR/local_init.lua"
    echo "✅ Created ~/.hammerspoon/local_init.lua from template"
else
    echo "✅ Preserved existing ~/.hammerspoon/local_init.lua"
fi

# 4. Optional CLI dependencies & native helpers
if [[ "$INSTALL_DEPS" == "1" ]]; then
    if command -v brew >/dev/null 2>&1; then
        if confirm "Install optional Homebrew CLI tools (ffmpeg, gifski, uv, ttyd)?"; then
            for formula in ffmpeg gifski uv ttyd; do
                if brew list --formula "$formula" >/dev/null 2>&1; then
                    echo "  ✓ $formula already installed"
                else
                    echo "  → Installing $formula..."
                    brew install "$formula" || echo "  ⚠️  Skipped $formula (install failed)"
                fi
            done
        fi
    else
        echo "ℹ️  Homebrew not found — skip CLI install (or click 'Install Tools' in the 🧰 menubar later)."
    fi

    # Compile Apple Vision OCR helper if swiftc is available
    if command -v swiftc >/dev/null 2>&1 && [[ ! -x "$TARGET_DIR/translator_helper/ocr_helper" ]]; then
        echo "🔨 Compiling Apple Vision OCR helper..."
        bash "$TARGET_DIR/translator_helper/build.sh" || echo "⚠️  OCR helper build failed (will retry on first use)"
    fi

    # Install translate_server Node.js deps if npm is available
    if command -v npm >/dev/null 2>&1 && [[ ! -d "$TARGET_DIR/translator_helper/translate_server/node_modules" ]]; then
        echo "📦 Installing Screen Translator Node.js dependencies..."
        (cd "$TARGET_DIR/translator_helper/translate_server" && npm install --silent) || echo "⚠️  npm install failed"
    fi

    # Install GitHub Device Login Playwright dependency
    if command -v npm >/dev/null 2>&1 && [[ ! -d "$TARGET_DIR/github_device/node_modules" ]]; then
        echo "📦 Installing GitHub Device Login dependency (playwright-core)..."
        (cd "$TARGET_DIR/github_device" && npm install --silent) || echo "⚠️  npm install failed"
    fi

    # Local Kokoro-82M speech model (~95 MB) + Python runtime for offline Read Aloud
    if [[ "$INSTALL_TTS" == "1" ]] && confirm "Download the local Kokoro-82M speech model for offline Read Aloud (~95 MB)?"; then
        install_kokoro_tts || echo "⚠️  Kokoro setup failed (Read Aloud falls back to macOS say)"
    fi
fi

echo ""
echo "🎉 Setup Complete!"
echo "--------------------------------------------------"
echo "Next steps:"
echo "  1. Add optional API keys in ~/.hammerspoon/.env"
echo "  2. Launch Hammerspoon and grant Accessibility + Screen Recording permissions"
echo "  3. Press Option + Z (⌥Z) to open the Unified Command Palette!"
