#!/bin/sh
# Runs ON THE IPAD (Theos at /var/mobile/theos). Builds Sweep.app and wraps it in an unsigned
# (ad-hoc/fake-signed) IPA at /var/mobile/sweep/Sweep.ipa. Sideloadly/AltStore re-sign it on install.
set -e
cd "$(dirname "$0")"
export THEOS=/var/mobile/theos
rm -rf .theos/obj packages Payload Sweep.ipa
make FINALPACKAGE=1 2>&1
APP=$(find .theos/obj -maxdepth 2 -name Sweep.app -type d | head -1)
[ -n "$APP" ] || { echo "Sweep.app not found"; exit 1; }
mkdir -p Payload
cp -R "$APP" Payload/
python3 - <<'EOF'
import os, zipfile
with zipfile.ZipFile("Sweep.ipa", "w", zipfile.ZIP_DEFLATED) as z:
    for root, dirs, files in os.walk("Payload"):
        for f in files:
            p = os.path.join(root, f)
            z.write(p, p)
EOF
ls -la Sweep.ipa
