#!/bin/zsh

set -euo pipefail

project_root=${0:A:h:h}
configuration=${1:-debug}
bundle_path="${project_root}/.build/Skiagrafia.app"
contents_path="${bundle_path}/Contents"
binary_path="${project_root}/.build/arm64-apple-macosx/${configuration}/SkiagrafiaMac"
engine_resources_path="${contents_path}/Resources/Engine"

cd "${project_root}"
swift build -c "${configuration}"

mkdir -p "${contents_path}/MacOS" "${contents_path}/Resources"
cp "${binary_path}" "${contents_path}/MacOS/SkiagrafiaMac"
cp "${project_root}/Scripts/Info.plist" "${contents_path}/Info.plist"
rm -rf "${engine_resources_path}"
mkdir -p "${engine_resources_path}"
install -m 755 "${project_root}/Engine/run-development-engine.sh" "${engine_resources_path}/run-development-engine.sh"
install -m 644 "${project_root}/Engine/skiagrafia_engine.py" "${engine_resources_path}/skiagrafia_engine.py"
install -m 644 "${project_root}/Engine/mlx_sam3_worker.py" "${engine_resources_path}/mlx_sam3_worker.py"
# The Swift binary is ad-hoc signed by the build, but copying it into the
# bundle invalidates that signature's resource envelope. Re-sign the complete
# development bundle so LaunchServices can run the locally built app. This is
# deliberately not a Developer ID distribution signature.
codesign --force --deep --sign - "${bundle_path}"
codesign --verify --deep --strict --verbose=2 "${bundle_path}"

printf 'Created development-only bundle %s\n' "${bundle_path}"
