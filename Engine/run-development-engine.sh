#!/bin/zsh

set -euo pipefail

engine_dir=${0:A:h}

# The development bundle copies this launcher below
# `Skiagrafia.app/Contents/Resources/Engine`. Preserve that observable
# distinction for the read-only preflight; the source-tree launcher remains a
# direct local helper. This does not alter how the sibling core is found.
if [[ "${engine_dir}" == *.app/Contents/Resources/Engine ]]; then
    export SKIAGRAFIA_BUNDLED_DEVELOPMENT_HELPER=1
fi

# The source-tree helper and the copy under .build/Skiagrafia.app share this
# launcher. Walk upward to find the sibling read-only Python checkout instead
# of baking an absolute development-machine path into the app bundle.
legacy_root=${SKIAGRAFIA_LEGACY_SOURCE:-}
if [[ -z "${legacy_root}" ]]; then
    search_root=${engine_dir}
    for _ in {1..8}; do
        candidate="${search_root:h}/skiagrafia"
        if [[ -d "${candidate}" ]]; then
            legacy_root=${candidate}
            break
        fi
        search_root=${search_root:h}
    done
fi

if [[ -z "${legacy_root}" || ! -d "${legacy_root}" ]]; then
    print -u2 "Skiagrafia development helper could not find the local sibling Python checkout. Set SKIAGRAFIA_LEGACY_SOURCE to an existing local checkout."
    exit 72
fi

# The copied adapter lives below Contents/Resources, where its source-tree
# default cannot infer the sibling checkout. Preserve an explicit user value
# or export the discovered local root for both launcher locations.
export SKIAGRAFIA_LEGACY_SOURCE="${legacy_root:A}"

core_python="${legacy_root}/.venv/bin/python"
if [[ ! -x "${core_python}" ]]; then
    print -u2 "Skiagrafia development helper requires the existing local Skiagrafia .venv Python runtime; it does not create, install, or sync one."
    exit 72
fi

# Never download, sync, or modify the sibling checkout while launching the
# development adapter. Execute its existing locked project environment rather
# than a bare uv-managed interpreter, which does not contain the MLX packages.
exec "${core_python}" "${engine_dir}/skiagrafia_engine.py"
