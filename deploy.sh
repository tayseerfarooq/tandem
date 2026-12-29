#!/bin/bash
# deploy.sh <adb serial>...   Builds both apps and installs the phone app on the given phones.
cd "$(dirname "$0")"; 
[ $# -gt 0 ] || { echo "Usage: ./deploy.sh <serial from 'adb devices'>"; exit 1; }
export JAVA_HOME="${JAVA_HOME:-$(/usr/libexec/java_home -v 17 2>/dev/null)}" ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
(mac/build.sh 2>&1 | grep -E "error|Built") &
(cd android && ./gradlew --console=plain -q assembleRelease 2>&1 | grep -E "^e:|FAILED") & wait
for s in "$@"; do (adb -s $s install -r android/app/build/outputs/apk/release/app-release.apk 2>&1 | tail -1 | sed "s/^/$s /"; adb -s $s shell am start -n com.tayseer.tandem/.MainActivity >/dev/null 2>&1) & done; wait
