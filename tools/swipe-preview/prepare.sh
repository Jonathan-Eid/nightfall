#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
runtime="${NIGHTFALL_SWIPE_RUNTIME:-${XDG_CACHE_HOME:-$HOME/.cache}/nightfall-swipe}"
rev=e8ade0e03bc18e9609e1f56afbd4394049185a99
model=https://huggingface.co/futo-org/futo-swipe/resolve/0a9a44bbe4d5b8aa8d1ff579ffc40d4861ae2467
mkdir -p "$runtime"
if [[ ! -d "$runtime/futo/.git" ]]; then
    git clone https://gitlab.futo.org/keyboard/swipe-library.git "$runtime/futo"
fi
git -C "$runtime/futo" checkout --detach "$rev"
if [[ -n "$(git -C "$runtime/futo" status --porcelain)" ]]; then
    echo "FUTO cache is dirty: use a clean NIGHTFALL_SWIPE_RUNTIME" >&2
    exit 1
fi
if [[ ! -s "$runtime/encoder.pte" ]]; then
    curl -fLsS "$model/honorable_sturgeon/model_fp32.pte" -o "$runtime/encoder.pte.partial"
    mv "$runtime/encoder.pte.partial" "$runtime/encoder.pte"
fi
printf '%s  %s\n' 725242bab5d14345e96ff214e8de2bfbc1f962c232d320df9c24cb82ffd1fbaf "$runtime/encoder.pte" | sha256sum --check
curl -fLsS "$model/LICENSE.md" -o "$runtime/FUTO-MODEL-LICENSE.md"
if [[ "${1:-}" == --assets-only ]]; then exit 0; fi
"${CXX:-c++}" -std=c++17 -O3 -shared -fPIC -Wl,--no-undefined \
    -I"$runtime/futo/include" "$here/rank.cpp" \
    "$runtime/futo/src/beam_search.cpp" "$runtime/futo/src/trie.cpp" \
    "$runtime/futo/src/unicode_case.cpp" -o "$runtime/futo_rank.so"
