#!/usr/bin/env bash
# Install the patched Monado runtime pair (libopenxr_monado.so + monado-service)
# into the installed Nightfall XR version, with backups and a manifest refresh.
#
#   ./install-runtime.sh <version-dir> <patched-targets-dir>
#
# <version-dir>        e.g. ~/.local/share/nightfall-meteor/xr/versions/<id>
# <patched-targets-dir> the patched build's src/xrt/targets directory
#                       (contains openxr/libopenxr_monado.so and service/monado-service)
set -euo pipefail

ver=${1:?version dir}
src=${2:?patched targets dir}
cache="$ver/.build-cache/meteor-xr/monado-linux-spike/capture-build/src/xrt/targets"
manifest="$ver/xr-runtime/manifest.json"
stamp=$(date +%Y%m%d-%H%M%S)
backup="$ver/.sonder-backup-$stamp"

[[ -f $src/openxr/libopenxr_monado.so ]] || { echo "missing libopenxr_monado.so in $src" >&2; exit 1; }
[[ -f $src/service/monado-service ]] || { echo "missing monado-service in $src" >&2; exit 1; }
[[ -f $manifest ]] || { echo "missing $manifest" >&2; exit 1; }

mkdir -p "$backup/openxr" "$backup/service"
cp -a "$cache/openxr/libopenxr_monado.so" "$backup/openxr/"
cp -a "$cache/service/monado-service" "$backup/service/"
echo "backed up to $backup"

install -m755 "$src/openxr/libopenxr_monado.so" "$cache/openxr/libopenxr_monado.so"
install -m755 "$src/service/monado-service" "$cache/service/monado-service"

python3 - "$manifest" "$cache" <<'PY'
import hashlib, json, pathlib, sys
manifest = pathlib.Path(sys.argv[1]); cache = pathlib.Path(sys.argv[2])
d = json.loads(manifest.read_text())
changed = []
for rel in list(d.get('sha256', {})):
    p = manifest.parent.parent / rel
    if not p.exists():
        # manifest paths are relative to the version dir
        p = manifest.parent.parent / rel
    if p.exists():
        new = hashlib.sha256(p.read_bytes()).hexdigest()
        if d['sha256'][rel] != new:
            d['sha256'][rel] = new
            changed.append(rel)
manifest.write_text(json.dumps(d, indent=1) + "\n")
print("manifest updated:", changed if changed else "no changes")
PY

systemctl --user restart nightfall-meteor.service
sleep 3
systemctl --user is-active nightfall-meteor.service
echo "revert: cp -a $backup/openxr/libopenxr_monado.so $cache/openxr/ && cp -a $backup/service/monado-service $cache/service/ && systemctl --user restart nightfall-meteor.service"
