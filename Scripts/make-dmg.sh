#!/bin/zsh

# A disk image holding the development bundle and the usual drop target.
# Unsigned and unnotarised, like the bundle it wraps: this is how a build
# travels between this desk's own machines, not how it is distributed.

set -euo pipefail

project_root=${0:A:h:h}
# Release by default, unlike build-app.sh: an image is made to be handed to
# another machine, and a debug binary is half again as large and slower.
configuration=${1:-release}
app_path="${project_root}/.build/Skiagrafia.app"

"${project_root}/Scripts/build-app.sh" "${configuration}"

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_path}/Contents/Info.plist")
dmg_path="${project_root}/.build/Skiagrafia-${version}.dmg"
staging_path=$(mktemp -d)
# mktemp gives 0700; the image inherits the mode, so widen it or the volume
# is unreadable by anyone but the account that built it.
chmod 755 "${staging_path}"
trap 'rm -rf "${staging_path}"' EXIT

cp -R "${app_path}" "${staging_path}/Skiagrafia.app"
ln -s /Applications "${staging_path}/Applications"

rm -f "${dmg_path}"
hdiutil create \
    -volname "Skiagrafia ${version}" \
    -srcfolder "${staging_path}" \
    -fs HFS+ \
    -format UDZO \
    -quiet \
    "${dmg_path}"

printf 'Created %s\n' "${dmg_path}"
