#!/usr/bin/env bash
# Stage pinned offline FUTO assets for the Godot Android Gradle export.
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
root="$(cd -- "$here/../.." && pwd)"
export NIGHTFALL_SWIPE_RUNTIME="${NIGHTFALL_SWIPE_RUNTIME:-$root/.build-cache/swipe-android}"
runtime="$NIGHTFALL_SWIPE_RUNTIME"
android_build="${1:?Pass the generated Godot Android Gradle directory}"
variant="${2:?Pass debug or release}"
case "$variant" in debug|release) ;; *) exit 2;; esac
# Honor the SDK aliases documented for manual builds as well as the CI alias.
source "$root/tools/build_support/native_xr_versions.sh"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
ndk="${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME:-$sdk/ndk/$NIGHTFALL_ANDROID_NDK_VERSION}}"
clang="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang++"
if [[ ! -x "$clang" ]]; then
    echo "Android NDK clang++ not found at $clang" >&2
    exit 1
fi
bash "$here/prepare.sh" --assets-only

# Published XNNPACK CPU AAR from the ExecuTorch 1.6 Android release.
aar="executorch-1.6.0-xnnpack.aar"
sha=e7b396227f0911938d4e6e3a6d1fbb1a4c2cffb243faf7a513d7d3f9c96a1cc7
if ! printf '%s  %s\n' "$sha" "$runtime/$aar" | sha256sum --check --status; then
    curl -fLsS --retry 2 'https://ossci-android.s3.amazonaws.com/executorch/release/1.6.0-xnnpack/executorch.aar' -o "$runtime/$aar.partial"
    printf '%s  %s\n' "$sha" "$runtime/$aar.partial" | sha256sum --check
    mv -- "$runtime/$aar.partial" "$runtime/$aar"
fi
notice="EXECUTORCH-LICENSE.txt"
notice_sha=c58707ea5d5c0ee17af7e16f1377e4d31ad1533492ab0bf9b87ebd9f718f9e7b
if ! printf '%s  %s\n' "$notice_sha" "$runtime/$notice" | sha256sum --check --status; then
    curl -fLsS --retry 2 'https://raw.githubusercontent.com/pytorch/executorch/v1.6.0/LICENSE' -o "$runtime/$notice.partial"
    printf '%s  %s\n' "$notice_sha" "$runtime/$notice.partial" | sha256sum --check
    mv -- "$runtime/$notice.partial" "$runtime/$notice"
fi

assets="$android_build/nightfallAssets/nightfall_swipe"
native="$android_build/libs/$variant/arm64-v8a"
mkdir -p "$assets" "$native" "$android_build/nightfallDependencies"
cp "$runtime/$aar" "$android_build/nightfallDependencies/$aar"
cp "$runtime/encoder.pte" "$runtime/FUTO-MODEL-LICENSE.md" "$runtime/$notice" "$assets/"
cp "$root/src/assets/keyboard_swipe/en_frequency.txt" "$assets/"
cp "$runtime/futo/LICENSE" "$assets/FUTO-RANKER-LICENSE.txt"
"$clang" -std=c++17 -O3 -shared -fPIC -fvisibility=hidden -static-libstdc++ \
    -Wl,--no-undefined,-z,max-page-size=16384 -I"$runtime/futo/include" \
    "$here/rank_android.cpp" "$here/rank.cpp" "$runtime/futo/src/beam_search.cpp" \
    "$runtime/futo/src/trie.cpp" "$runtime/futo/src/unicode_case.cpp" \
    -o "$native/libnightfall_swipe_rank.so"
