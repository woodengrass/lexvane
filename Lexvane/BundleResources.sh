#!/bin/sh
set -eu
cd "$SRCROOT"
info=$SCRIPT_OUTPUT_FILE_0
destination=$SCRIPT_OUTPUT_FILE_1
pack=.agent/vocabulary-release/LexvaneVocabulary.json
rm -f "$destination" "$SCRIPT_OUTPUT_FILE_3"

build_index() {
    unset SDKROOT SWIFT_EXEC IPHONEOS_DEPLOYMENT_TARGET
    indexer="$DERIVED_FILE_DIR/vocabulary-index"
    if [ ! -x "$indexer" ] || [ "$SCRIPT_INPUT_FILE_2" -nt "$indexer" ] || [ "$SCRIPT_INPUT_FILE_3" -nt "$indexer" ]; then
        xcrun --sdk macosx swiftc "$SCRIPT_INPUT_FILE_2" "$SCRIPT_INPUT_FILE_3" -o "$indexer"
    fi
    if ! fingerprint=$("$indexer" "$destination" "$SCRIPT_OUTPUT_FILE_3"); then
        # A damaged local pack must still reach the Debug app's error screen.
        [ "$CONFIGURATION" = Debug ] || exit 1
        return
    fi
    plutil -insert LexvaneIndexSHA256 -string "$fingerprint" "$info"
    rm -f "$destination"
}

plutil -create xml1 "$info"
plutil -insert ITSAppUsesNonExemptEncryption -bool NO "$info"
if [ -n "${LexvanePrivacyPolicyURL:-}" ]; then
    plutil -insert LexvanePrivacyPolicyURL -string "$LexvanePrivacyPolicyURL" "$info"
fi
if [ -n "${LexvanePrivacyContact:-}" ]; then
    plutil -insert LexvanePrivacyContact -string "$LexvanePrivacyContact" "$info"
fi

if [ "$CONFIGURATION" = Debug ] || { [ ! -e "$pack" ] && [ ! -L "$pack" ]; }; then
    if [ "$ACTION" = install ]; then
        echo "error: Archive / Install 須使用非 Debug 設定及已核准的 ${pack}。" >&2
        exit 1
    fi
    if [ "$CONFIGURATION" = Debug ]; then
        cp "$SCRIPT_INPUT_FILE_1" "$SCRIPT_OUTPUT_FILE_2"
        if [ -f "$pack" ]; then
            cp "$pack" "$destination"
            build_index
        fi
    fi
    exit 0
fi

# ContentKit runs on the build host, even for iPhone and simulator builds.
unset SDKROOT SWIFT_EXEC IPHONEOS_DEPLOYMENT_TARGET
receipt=$(xcrun --sdk macosx swift run --package-path tools/ContentKit contentkit vocabulary verify --root content --pack "$pack")
echo "$receipt"
# A simulation can also verify. Only copy the exact bytes covered by a real review.
staged="$DERIVED_FILE_DIR/LexvaneVocabulary.json"
cp "$pack" "$staged"
digest=$(shasum -a 256 "$staged")
case "$receipt" in
    "valid=true command=vocabulary-verify "*" scope=records-only sha256=${digest%% *}") mv "$staged" "$destination" ;;
    *) echo "error: 詞庫為模擬資料或與核對結果不符，禁止打包。" >&2; exit 1 ;;
esac
build_index
