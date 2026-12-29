#!/bin/bash
# testapp.sh <folder>: builds a scriptable copy with its own identity and keys (see TestDriver.swift).
cd "$(dirname "$0")"; swift build -c release -Xswiftc -DTANDEM_TEST --scratch-path .build-test 2>&1 | grep -E "error" 
T="$1/TandemTest.app"; rm -rf "$T"; mkdir -p "$T/Contents/MacOS"; cp Info.plist "$T/Contents/"
cp .build-test/release/Tandem "$T/Contents/MacOS/"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier com.tayseer.tandem.test" -c "Set CFBundleName TandemTest" -c "Delete CFBundleURLTypes" -c "Delete CFBundleDocumentTypes" "$T/Contents/Info.plist"
codesign --force --sign "$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')" "$T" 2>/dev/null
