#!/bin/bash
set -euo pipefail

original=$1
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
app="$temp/Lexvane.app"
cp -R "$original" "$app"
xcrun swiftc tools/ReleaseCheck/main.swift -o "$temp/release-check"
baseline=$("$temp/release-check" "$app") || true

rejects() {
    local plist=$1 key=$2 label=$3 result
    if [[ "$baseline" == *"阻塞：$label"* ]]; then
        echo "Cannot isolate $key: the original app already failed $label" >&2
        return 1
    fi
    plutil -remove "$key" "$app/$plist"
    if result=$("$temp/release-check" "$app") || [[ "$result" != *"阻塞：$label"* ]]; then
        echo "Release gate did not reject missing $key:" >&2
        echo "$result" >&2
        return 1
    fi
    cp "$original/$plist" "$app/$plist"
    echo "Release gate rejected missing $key"
}

rejects Info.plist LexvanePrivacyPolicyURL LexvanePrivacyPolicyURL
rejects Info.plist LexvanePrivacyContact LexvanePrivacyContact
rejects Info.plist ITSAppUsesNonExemptEncryption ITSAppUsesNonExemptEncryption
rejects PrivacyInfo.xcprivacy NSPrivacyCollectedDataTypes.2 PrivacyInfo.xcprivacy
rejects PrivacyInfo.xcprivacy NSPrivacyAccessedAPITypes.0 PrivacyInfo.xcprivacy
