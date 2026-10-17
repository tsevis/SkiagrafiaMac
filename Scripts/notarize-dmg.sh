#!/bin/zsh
#
# Builds the release app, Developer ID signs it, packages it as a disk image,
# notarizes and staples the image, then asks Gatekeeper about both.
#
#   Scripts/notarize-dmg.sh              full run, submits to Apple
#   Scripts/notarize-dmg.sh --sign-only  sign and package; stop before Apple
#
# Credentials live in the keychain, never here: the signing identity's private
# key, and the notarytool profile stored with
#   xcrun notarytool store-credentials crewlistr-notary

set -euo pipefail

readonly SIGN_ID="Developer ID Application: CHARALAMPOS TSEVIS (TN899J6HRF)"
readonly NOTARY_PROFILE="crewlistr-notary"
readonly NOTARY_TIMEOUT="30m"

die() { print -u2 "error: $*"; exit 1; }
log() { print "==> $*"; }

sign_only=0
case "${1:-}" in
    "") ;;
    --sign-only) sign_only=1 ;;
    *) die "usage: $0 [--sign-only]" ;;
esac

project_root=${0:A:h:h}
app_path="${project_root}/.build/Skiagrafia.app"

security find-identity -v -p codesigning | grep -qF "${SIGN_ID}" \
    || die "signing identity not in the keychain: ${SIGN_ID}"
if (( ! sign_only )); then
    xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1 \
        || die "notary profile '${NOTARY_PROFILE}' missing; run notarytool store-credentials"
fi

"${project_root}/Scripts/build-app.sh" release

sign() {
    codesign --force --options runtime --timestamp --sign "${SIGN_ID}" "$1"
}

# build-app.sh seals the bundle with an ad-hoc `--deep` signature. Re-sign
# every Mach-O bottom-up instead, deepest path first, so nested code carries
# the Developer ID before the bundle that contains it is sealed. Detect by
# content: a helper with no extension or no executable bit is still rejected
# by Apple if it keeps its ad-hoc signature.
log "signing ${app_path:t}"
main_executable="${app_path}/Contents/MacOS/$(/usr/libexec/PlistBuddy \
    -c 'Print :CFBundleExecutable' "${app_path}/Contents/Info.plist")"
nested=()
for f in "${app_path}"/**/*(.D); do
    [[ "${f}" == "${main_executable}" ]] && continue
    [[ "$(file -b "${f}")" == Mach-O* ]] && nested+=("${#${f//[^\/]/}} ${f}")
done
for entry in "${(@On)nested}"; do
    sign "${entry#* }"
done
sign "${app_path}"
codesign --verify --strict --verbose=2 "${app_path}"

signature=$(codesign -dv --verbose=4 "${app_path}" 2>&1)
[[ "${signature}" == *flags=*runtime* ]] || die "hardened runtime missing"
[[ "${signature}" == *Timestamp=* ]] || die "secure timestamp missing"
[[ "${signature}" == *"Authority=${SIGN_ID}"* ]] || die "not signed by ${SIGN_ID}"

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "${app_path}/Contents/Info.plist")
dmg_path="${project_root}/.build/Skiagrafia-${version}.dmg"
staging_path=$(mktemp -d)
mount_path=$(mktemp -d)
cleanup() {
    hdiutil detach -quiet "${mount_path}" 2>/dev/null || true
    rm -rf "${staging_path}" "${mount_path}"
}
trap cleanup EXIT

# mktemp gives 0700 and the image inherits the staging folder's mode, so
# without this the volume root opens for nobody but the account that built it.
log "building ${dmg_path:t}"
chmod 755 "${staging_path}"
ditto "${app_path}" "${staging_path}/Skiagrafia.app"
ln -s /Applications "${staging_path}/Applications"
rm -f "${dmg_path}"
hdiutil create -volname "Skiagrafia ${version}" -srcfolder "${staging_path}" \
    -fs HFS+ -format UDZO -quiet "${dmg_path}"
codesign --force --timestamp --sign "${SIGN_ID}" "${dmg_path}"
codesign --verify --strict "${dmg_path}"

if (( ! sign_only )); then
    log "submitting to the Apple notary service"
    xcrun notarytool submit "${dmg_path}" --keychain-profile "${NOTARY_PROFILE}" \
        --wait --timeout "${NOTARY_TIMEOUT}" \
        || die "notarization failed; read: xcrun notarytool log <id> --keychain-profile ${NOTARY_PROFILE}"
    xcrun stapler staple "${dmg_path}"
    xcrun stapler validate "${dmg_path}"
fi

log "checking the image as a downloader would see it"
hdiutil attach -nobrowse -readonly -noautoopen -quiet \
    -mountpoint "${mount_path}" "${dmg_path}"
root_mode=$(stat -f %Lp "${mount_path}")
[[ "${root_mode}" == 755 ]] || die "volume root is ${root_mode}, expected 755"
codesign --verify --strict "${mount_path}/Skiagrafia.app"

if (( sign_only )); then
    print "Signed, not notarized: ${dmg_path}"
    print "Gatekeeper rejects it until notarized; rerun without --sign-only."
    exit 0
fi

spctl -a -t open --context context:primary-signature -vv "${dmg_path}"
spctl -a -vv "${mount_path}/Skiagrafia.app"
print "Notarized and stapled: ${dmg_path}"
