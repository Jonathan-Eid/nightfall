# Runtime patches for SonderGear body tracking

`monado-xdev-waist.patch` adds an external device — the **waist** — to Monado's
xdev space, so a body tracker can be published into the OpenXR runtime and read
by apps through `XR_MNDX_xdev_space`. It also carries the capture/encoder hooks
the Meteor spike already needs.

Origin: generated with `diff -ruN` between the pristine Monado tree and the
patched build tree used by `halley-setup/apps/vut-runtime-driver/bench.sh`, on
2026-12-10. 12 files, ~716 lines.

## Apply and build

```sh
tar xf monado.tar.gz            # pristine tree used by the spike
cd <monado>
git apply /path/to/patches/monado-xdev-waist.patch
# then build the two targets the runtime needs:
#   src/xrt/targets/openxr/libopenxr_monado.so
#   src/xrt/targets/service/monado-service
```

## Install into the running Nightfall

```sh
./scripts/install-runtime-with-waist.sh \
  ~/.local/share/nightfall-meteor/xr/versions/<id> \
  <patched-build>/src/xrt/targets
```

It backs up both binaries first, updates the SHA-256 entries in
`xr-runtime/manifest.json`, and restarts `nightfall-meteor`. The revert command
is printed on success.

## Provenance is enforced by the runtime

`VUT_TRACKER_SOURCE` is read at service start and fixes what the waist may claim
(`synthetic`, `replay`, or `real`). Packets whose provenance bits disagree are
dropped, so a recorded trajectory can never appear as LIVE.
