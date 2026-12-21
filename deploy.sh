#!/bin/sh
# Build on the iPad, sign with the developer certificate, install on the iPhone over USB.
# Signing files live outside the repo in ~/.sweep-signing (dev.key, dev.pem, Sweep_Dev.mobileprovision).
set -e
cd "$(dirname "$0")"
K="$HOME/.sweep-signing"
ZSIGN="$HOME/tools/zsign/zsign.exe"
IOS="$HOME/tools/go-ios/ios.exe"

echo "== build on iPad"
scp -q main.m ipad:/var/mobile/sweep/main.m
scp -q Resources/Info.plist ipad:/var/mobile/sweep/Resources/Info.plist
ssh ipad 'sh /var/mobile/sweep/build.sh' 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E "error|warning" && { echo "build failed"; exit 1; } || true
scp -q ipad:/var/mobile/sweep/Sweep.ipa Sweep.ipa

echo "== sign"
"$ZSIGN" -q -k "$K/dev.key" -c "$K/dev.pem" -m "$K/Sweep_Dev.mobileprovision" -o Sweep-signed.ipa Sweep.ipa

echo "== install on iPhone"
"$IOS" install --path=Sweep-signed.ipa 2>&1 | grep -E "installation successful|error|Error" || true
