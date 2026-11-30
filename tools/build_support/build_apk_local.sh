#!/usr/bin/env bash
# Build the unsigned Quest APK on this PC with the same pinned steps as
# .github/workflows/android-tag-apk.yml, then sign and optionally install it.
#
# Usage: tools/build_support/build_apk_local.sh [--version X.Y.Z-ci.N] [--install]
# Needs: ninja, nasm, yasm, gperf, zip, JDK 17, rustup (1.92.0 + aarch64-linux-android),
#        pip venv with scons==4.9.1 cmake==3.31.6, Android SDK/NDK from native_xr_versions.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

VERSION="0.9.2-ci.local"; INSTALL=0
while (($#)); do
  case "$1" in
    --version) VERSION="${2#v}"; shift 2 ;;
    --install) INSTALL=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Android/Sdk}"
export PATH="$HOME/.cargo/bin:${NIGHTFALL_BUILD_VENV:-$HOME/.local/opt/nf-build-venv}/bin:$JAVA_HOME/bin:$PATH"
export NIGHTFALL_BUILD_JOBS="${NIGHTFALL_BUILD_JOBS:-$(nproc)}"
export GITHUB_ENV="$ROOT/.build-cache/local-android.env"
mkdir -p "$ROOT/.build-cache"; : > "$GITHUB_ENV"

rustup override set 1.92.0 >/dev/null
bash tools/ci/prepare_android.sh --downloads-only
set -a; source "$GITHUB_ENV"; set +a
export NIGHTFALL_CI_CACHE="${NIGHTFALL_CI_CACHE:-$ROOT/.build-cache/ci-android}"

bash tools/ci/native_xr_cache.sh ensure
bash tools/ci/prepare_android.sh --stream-only
bash build.sh --release --unsigned --version "$VERSION"

unsigned="$ROOT/Nightfall-Android-arm64-v8a-unsigned.apk"
tools="$ANDROID_HOME/build-tools/36.1.0"
out="$ROOT/build/local-apk"; mkdir -p "$out"
aligned="$out/Nightfall-$VERSION-aligned.apk"
signed="$out/Nightfall-$VERSION-arm64-v8a.apk"
"$tools/zipalign" -P 16 -f 4 "$unsigned" "$aligned"
"$tools/apksigner" sign --ks "$HOME/.android/hermes-local-signing.p12" \
  --ks-pass "file:$HOME/.android/hermes-local-signing.pass" --out "$signed" "$aligned"
"$tools/apksigner" verify "$signed"
sha256sum "$signed"
if ((INSTALL)); then adb install -r "$signed"; fi
echo "APK: $signed"
