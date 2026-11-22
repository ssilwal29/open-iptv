#!/usr/bin/env bash
# Hands an OpenRouter API key to OpenIPTV running in the tvOS Simulator, whose
# text fields can't paste from the Mac (tvOS has no pasteboard).
#
# Relaunches the app with OPENROUTER_API_KEY in its launch environment; a
# Simulator build stores the key in the Keychain at startup, exactly as if it
# had been typed into Settings → AI Clean-up. The key never touches the repo
# or the shared Xcode scheme, and it isn't passed on a command line.
#
#   ./scripts/sim-openrouter-key.sh               # prompts (paste with ⌘V)
#   pbpaste | ./scripts/sim-openrouter-key.sh     # straight from the clipboard
#   SIM_DEVICE=<udid> ./scripts/sim-openrouter-key.sh   # not the booted one
#
# The app must already be installed on that simulator (run it from Xcode
# once) and built with signing, as Xcode does by default: unsigned builds
# can't use the Keychain.
set -euo pipefail

BUNDLE_ID="io.OpenIPTV"
DEVICE="${SIM_DEVICE:-booted}"

if [ -t 0 ]; then
    read -rsp "OpenRouter API key: " key
    echo
else
    IFS= read -r key || true
fi
key="$(printf '%s' "$key" | tr -d '[:space:]')"

if [ -z "$key" ]; then
    echo "error: no key given" >&2
    exit 1
fi
case "$key" in
    sk-or-*) ;;
    *) echo "warning: OpenRouter keys normally start with sk-or-; using it anyway" >&2 ;;
esac

if ! xcrun simctl get_app_container "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1; then
    echo "error: $BUNDLE_ID isn't installed on simulator '$DEVICE'. Run the app from Xcode first." >&2
    exit 1
fi

SIMCTL_CHILD_OPENROUTER_API_KEY="$key" \
    xcrun simctl launch --terminate-running-process "$DEVICE" "$BUNDLE_ID" >/dev/null

echo "Relaunched OpenIPTV with the key (ends in ${key: -4}). Settings → AI Clean-up should show ••••${key: -4}."
