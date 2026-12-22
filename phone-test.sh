#!/bin/sh
# Hands-off test run on a USB-connected phone: launch Sweep, record the log, take a screenshot,
# pull Sweep's startup log. Usage: ./phone-test.sh <udid> [seconds]
# Needs the phone plugged in, unlocked once, trusted, and in Developer Mode (iOS 17+ goes through
# go-ios's userspace tunnel, started here if it isn't running).
set -u
U=${1:?udid}; T=${2:-40}
I=~/tools/go-ios/ios.exe
OUT=${OUT:-./phone-test-out}; mkdir -p "$OUT"
export ENABLE_GO_IOS_AGENT=user

$I list | grep -q "$U" || { echo "phone $U not connected"; exit 1; }
$I tunnel ls >/dev/null 2>&1 || { $I tunnel start --userspace >"$OUT/tunnel.txt" 2>&1 & sleep 8; }
$I image auto --udid="$U" >/dev/null 2>&1

$I kill com.pavangovu.sweep --udid="$U" >/dev/null 2>&1
( timeout "$T" $I syslog --udid="$U" 2>/dev/null > "$OUT/syslog.txt" ) &
sleep 2
$I launch com.pavangovu.sweep --udid="$U" 2>&1 | grep -v WARN | tail -1
sleep 8
$I screenshot --udid="$U" --output="$OUT/screen.png" >/dev/null 2>&1 && echo "screenshot: $OUT/screen.png"
wait
$I fsync --udid="$U" --app=com.pavangovu.sweep pull --srcPath=Documents/sweep-startup.txt --dstPath="$OUT/" >/dev/null 2>&1
echo "== Sweep startup log"; tail -15 "$OUT/sweep-startup.txt" 2>/dev/null
echo "== photo prompt steps"
sed 's/\\u003c/</g;s/\\u003e/>/g' "$OUT/syslog.txt" | grep -E 'tccd.*(kTCCServicePhotos.*pavangovu|PROMPTING|AUTHREQ_RESULT.*desired_auth=2|Authenticating|staged)' | cut -c1-220 | tail -20
