# Running 32-bit OpenVR game (GTR2) with xrizer via umu/Proton + Monado

Full journey from "nothing works, HMD dark" to "runtime stack fully
functional" (rendering pending a game-side timing tweak).

Environment as of 2026-07-10:
- GE-Proton11-1 (via umu-launcher)
- xrizer main @ v0.5-17-g3131956
- Monado (host build, 64-bit `monado-service` running)
- WINEPREFIX = `~/Games/CompatLayers/prefixes/.wine-proton-dxvk-global`
- Game: GTR2 (Windows 32-bit, D3D9) + MEEC Bench VR plugin

## The story: symptoms → causes → fixes

### Symptom 1: `Failed to initialize SteamVR runtime.  Error: 105`

Error 105 = `VRInitError_Init_InterfaceNotFound`.

Trace (`WINEDEBUG=+vrclient` in `~/Games/SimTools/steam-default.log`)
showed the game's 32-bit `vrclient.dll` shim printing:

    err:vrclient:get_vulkan_extensions_from_registry Could not query VR state, status 0x2
    trace:vrclient:load_vrclient Error getting extensions from registry.
    (then vrclient.dll immediately unloads)

**Cause:** Proton's 32-bit `vrclient.dll` shim refuses to `dlopen`
the Linux `vrclient.so` (i.e. xrizer) until three values exist under
`HKCU\Software\Wine\VR`:

    "state"                              REG_DWORD  = 1
    "openvr_vulkan_instance_extensions"  REG_SZ
    "openvr_vulkan_device_extensions"    REG_SZ

Normally `wineopenxr64.exe` writes them at prefix setup. But no
32-bit `wineopenxr.dll` exists in Proton (only 64-bit), and the
64-bit registry populator itself fails first, so keys stay empty.

**Fix:** back up `user.reg`, then pre-populate manually. Direct edit
into the `[Software\\Wine\\VR]` block worked when `umu-run reg add`
of the DWORD did not:

    "state"=dword:00000001
    "openvr_vulkan_instance_extensions"=""
    "openvr_vulkan_device_extensions"=""

The two extension `REG_SZ` values may be **empty strings**, but the
keys must **exist** — deleting them causes the shim to bail again.
Verified 2026-07-10: blanking works, removing does not. For a D3D9
game like GTR2, DXVK doesn't consume these strings at all.

### Symptom 2: xrizer log appears but panics

    ~/.local/state/xrizer/xrizer.txt:
    panicked at src/openxr_data.rs:115:14:
    Failed to load OpenXR loader — is libopenxr-loader installed?:
        DlOpen { desc: "libopenxr_loader.so: wrong ELF class: ELFCLASS64" }

**Cause:** xrizer without the `static-openxr` cargo feature does
`dlopen("libopenxr_loader.so")` at startup. Inside the
pressure-vessel container the default ld.so search resolves to the
64-bit loader (32-bit i386 loader isn't in the container's search
path, and even setting `LD_LIBRARY_PATH` / RPATH `$ORIGIN` didn't
help — pressure-vessel and/or wine sanitize the env).

**Fix:** rebuild xrizer with the loader statically linked in — no
dlopen needed:

    cargo xbuild --release --target i686-unknown-linux-gnu --features static-openxr
    cargo xbuild --release --features static-openxr   # 64-bit too — Proton probes it

### Symptom 3: xrizer runs but `ERROR_RUNTIME_UNAVAILABLE`

    Creating OpenXR data failed: EnumeratingExtensionsFailed(ERROR_RUNTIME_UNAVAILABLE)

**Cause:** the 32-bit OpenXR loader baked into xrizer needs a
32-bit `libopenxr_monado.so`. Distros don't ship one — Monado is
only packaged as 64-bit.

**Fix:** build Monado's client-side pieces as 32-bit. See
`monado/tiw-notes-32bit.md`. Server, drivers, and compositor stay
64-bit — the 32-bit `libopenxr_monado.so` just speaks IPC to the
running 64-bit `monado-service`.

After install, point at the new json:

    export XR_RUNTIME_JSON=/run/host/usr/local/share/openxr/1/openxr_monado32.json

### Symptom 4: still `ERROR_RUNTIME_UNAVAILABLE`

    Creating OpenXR data failed: InstanceCreationFailed(ERROR_RUNTIME_UNAVAILABLE)

Note the different variant — extension enumeration succeeded, now
instance creation fails.

**Cause A:** the runtime JSON had absolute `library_path`
`/usr/local/lib/...` but `/usr/local` isn't visible inside the
pressure-vessel container. Rewrote json to use `/run/host/...`
prefix (which maps to host root inside the container).

**Cause B:** `monado-service` wasn't running. `gamemode-start`
(host) followed by `monado-service` needs to be up first.

### Symptom 5: game runs, tracking works, HMD stays black

Log shows Submit Left / Submit Right / SetOverlayTexture cycling,
but never `projection layer present` / `frame submitted`.

**Cause:** game called
`IVRCompositor::SetExplicitTimingMode(Explicit_ApplicationPerformsPostPresentHandoff)`.
In that mode xrizer's WaitGetPoses does NOT auto-invoke
`PostPresentHandoff`, and only `PostPresentHandoff` actually calls
xrizer's `end_frame` (which submits the OpenXR composition layers
to Monado). The game promises to call `PostPresentHandoff` and
doesn't → `end_frame` never runs → nothing is submitted to the
compositor.

**Workarounds:**
1. Game/plugin config: enable a "runtime performs post-present
   handoff" option if one exists (e.g. in CCGEP / MEEC Bench).
2. Patch xrizer to auto-call `PostPresentHandoff` at end of frame
   regardless of timing mode.
3. Patch xrizer to ignore `SetExplicitTimingMode` (force Implicit).

**2026-07-12 update:** the HMD-black symptom on our stack turned
out to be entirely caused by the canting bug below, not by the
timing mode. Once cant was preserved, the world rendered.

### Symptom 6: canted HMD (Pimax) shows a narrow, cropped FOV

Pimax 5K XR has canted panels. On Windows / SteamVR, OpenVR
handles this via asymmetric `GetProjectionRaw` + rotated
`GetEyeToHeadTransform`. Under xrizer the effective FOV was
tiny and the world looked cropped to a central slice — as if
the eyes were parallel and the canted-away region was outside
the projection frustum.

**Cause:** `src/system.rs::ViewCache::get_views_view_space`
explicitly flattened per-eye orientations to identity ("parallel
views") and `get_views_other_space` multiplied out the cant from
LOCAL/STAGE views too. So no matter what Monado reported,
xrizer erased all cant on the way to the game.

**Fix:** stop rewriting orientations. Keep OpenXR's per-eye
`view.pose.orientation` as-is, and pass identity as the
`view_data_orientations_inverse` so LOCAL/STAGE also carry the
canted rotations through. Result: `GetEyeToHeadTransform` now
returns a rotation-carrying matrix, `GetProjectionRaw` returns
each eye's true asymmetric frustum, and the game renders the
full canted FOV.

Toggle for A/B testing at runtime (no rebuild required):
- `touch /tmp/xrizer_no_cant` → old flatten behavior
- `rm  -f /tmp/xrizer_no_cant` → preserve cant (new)

### Side-fix: skybox `clear_skybox` DEVICE_LOST panic

`IVRCompositor::ClearSkyboxOverride` → `OverlayMan::clear_skybox`
→ drops skybox overlays → cascades into `VulkanData::drop` →
`device.device_wait_idle().unwrap()` returns `ERROR_DEVICE_LOST`
→ xrizer panics and takes the game down.

We don't render the skybox anyway, so `clear_skybox` was made a
no-op. The real fix is to either drop the `unwrap` on
`device_wait_idle` or investigate why the temporary VulkanData
holds a device that's already lost by the time skybox teardown
happens. Filed under "later".

## Building xrizer 32-bit + 64-bit

Prereqs (Mint/Ubuntu):

    sudo apt install -y glslc gcc-multilib g++-multilib libc6-dev-i386 \
        libx11-dev:i386 libxxf86vm-dev:i386 libxrandr-dev:i386 libwayland-dev:i386

    rustup target add i686-unknown-linux-gnu

Build (BOTH arches — Proton loads a 64-bit registry-populator probe
even for 32-bit games):

    cargo xbuild --release --target i686-unknown-linux-gnu --features static-openxr
    cargo xbuild --release --features static-openxr

Outputs:

    target/i686-unknown-linux-gnu/release/libxrizer.so
    target/i686-unknown-linux-gnu/release/bin/vrclient.so       (symlink → 32-bit libxrizer.so)
    target/release/libxrizer.so
    target/release/bin/linux64/vrclient.so                      (symlink → 64-bit libxrizer.so)

Also symlink the 64-bit vrclient under the 32-bit runtime dir, so
the same `PROTON_VR_RUNTIME` value is complete for both shims:

    ln -sf /home/vl/Dev/vr/xrizer/target/release/libxrizer.so \
        /home/vl/Dev/vr/xrizer/target/i686-unknown-linux-gnu/release/bin/linux64/vrclient.so

## `openvrpaths.vrpath`

Put xrizer's 32-bit runtime dir first in `~/.config/openvr/openvrpaths.vrpath`
(back up the original first). Proton also copies its own version
into the prefix at `C:\vrclient\` — that path is what the game shim
actually reads, but the host json seeds the initial setup.

## Launch script env (working state)

Key entries in `~/Games/GTR2/MEEC Bench/launch-xrizer-vr.sh`:

    export PROTONPATH=~/Games/CompatLayers/GE-Proton
    export WINEPREFIX=~/Games/CompatLayers/prefixes/.wine-proton-dxvk-global
    export XR_RUNTIME_JSON=/run/host/usr/local/share/openxr/1/openxr_monado32.json
    export PRESSURE_VESSEL_FILESYSTEMS_RW="$XDG_RUNTIME_DIR/monado_comp_ipc:/home/vl/Dev/vr/xrizer"
    export VR_OVERRIDE=/home/vl/Dev/vr/xrizer/target/i686-unknown-linux-gnu/release
    export PROTON_VR_RUNTIME="$VR_OVERRIDE"

    # Optional debug:
    # export PROTON_LOG=1 PROTON_LOG_DIR=~/Games/SimTools
    # export WINEDEBUG=+vrclient
    # export RUST_LOG=trace XR_LOADER_DEBUG=all

Also ensure the host has `monado-service` running (after
`gamemode-start`).

## Debug playbook

- xrizer log: `~/.local/state/xrizer/xrizer.txt`. Absence = Proton
  vrclient shim bailed before dlopening xrizer.
- Full wine trace: `PROTON_LOG=1` + `PROTON_LOG_DIR=...` + relevant
  `WINEDEBUG` channels.
- Monado log: wherever you redirect `monado-service`'s stdout
  (e.g. `~/Games/SimTools/monado.log`). Look for
  `client_connected` + `application_name` to confirm the game
  actually attached.
- Probe inside the pressure-vessel container: grab the
  `steam-runtime-launch-client --bus-name=:1.NNN -- bash` hint
  Proton prints and run it in another terminal within seconds
  (the container tears down fast). Handy for verifying that json
  paths, libs, and env vars are visible where you think they are.

## Why the stack is fragile

- 32-bit `wineopenxr.dll` doesn't exist in Proton → registry
  populator step must be faked.
- xrizer 32-bit isn't built by upstream CI — build is unofficial.
- Monado ships no 32-bit runtime; must be built from source with
  drivers disabled.
- Container-reserved paths (`/usr`, `/lib`) force use of
  `/run/host/...` prefixes for both the runtime JSON and any
  library paths referenced by it.
- Some games use `Explicit_ApplicationPerformsPostPresentHandoff`
  and forget to call it, requiring an xrizer patch or game-side
  option to actually see rendered frames.

## Summary — what actually works

The full stack that got GTR2/MEEC to connect (tracking + IPC
green; rendering pending PostPresentHandoff fix):

1. **xrizer 32-bit + 64-bit**, both built release with
   `--features static-openxr`. Proton loads both shims for a
   32-bit game; without `static-openxr` the 32-bit build dlopens
   the wrong loader inside the container. `static-openxr` also
   means **no system 32-bit OpenXR loader is needed**.
   - `target/i686-unknown-linux-gnu/release/libxrizer.so` (32-bit)
   - `target/release/libxrizer.so` (64-bit)
   - Cross symlink inside the 32-bit tree:
     `target/i686-unknown-linux-gnu/release/bin/linux64/vrclient.so`
     → `../../../release/libxrizer.so`, so the 64-bit shim also
     resolves when `VR_OVERRIDE` points at the 32-bit dir.

2. **32-bit Monado client** built with all drivers OFF,
   `XRT_FEATURE_STEAMVR_PLUGIN=OFF`, service-mode ON. Server link
   fails (missing i386 libuvc/libusb/libbsd) — ignored, we only
   need the client. Installed:
   - `/usr/local/lib/i386-linux-gnu/libopenxr_monado.so` — the
     only file the OpenXR loader actually uses. (`libmonado.so*`
     is the management API and is **not required**.)
   - `/usr/local/share/openxr/1/openxr_monado32.json` with
     `library_path` prefixed `/run/host/...`.

3. **Wine registry populated by hand** in the prefix's
   `user.reg`, under `[Software\\Wine\\VR]`:
   - `state=dword:00000001`
   - `openvr_vulkan_instance_extensions` (REG_SZ, may be empty — key must exist)
   - `openvr_vulkan_device_extensions` (REG_SZ, may be empty — key must exist)

4. **Launch env** (see `launch-xrizer-vr.sh`):
   - `XR_RUNTIME_JSON=/run/host/usr/local/share/openxr/1/openxr_monado32.json`
   - `PRESSURE_VESSEL_FILESYSTEMS_RW="$XDG_RUNTIME_DIR/monado_comp_ipc:/home/vl/Dev/vr/xrizer"`
   - `VR_OVERRIDE=/home/vl/Dev/vr/xrizer/target/i686-unknown-linux-gnu/release`

5. **Host runtime running first**: `gamemode-start` then
   `monado-service` (background). Confirm via
   `client_connected application_name='GTR2'` in monado log.

Result: OpenVR init succeeds, xrizer attaches, Monado sees the
client, tracking flows, Submit Left/Right called each frame.
Remaining: HMD stays black until game's timing-mode / PostPresentHandoff
issue is addressed (CCGEP toggle or xrizer patch).

## Undo — step by step (for next session)

Do in this order. Each step is independent unless noted.

1. **Registry** — restore prefix:
   ```
   cp ~/Games/CompatLayers/prefixes/.wine-proton-dxvk-global/user.reg.bak-20260710-175850 \
      ~/Games/CompatLayers/prefixes/.wine-proton-dxvk-global/user.reg
   ```
   (Make sure no wine process from that prefix is running.)

2. **Launch script**:
   `rm "/home/vl/Games/GTR2/MEEC Bench/launch-xrizer-vr.sh"` (plus
   any `.desktop` referencing it).

3. **32-bit Monado runtime JSON**:
   `sudo rm /usr/local/share/openxr/1/openxr_monado32.json`

4. **32-bit Monado client libs**:
   ```
   sudo rm /usr/local/lib/i386-linux-gnu/libopenxr_monado.so
   sudo rmdir --ignore-fail-on-non-empty /usr/local/lib/i386-linux-gnu
   ```
   (`libmonado.so*` was already removed and confirmed unneeded
   2026-07-10 — that's the management API, not the OpenXR runtime.)

5. **32-bit OpenXR loader** — already removed and confirmed
   unneeded 2026-07-10 (xrizer's `static-openxr` feature bakes
   the loader in). If it comes back, remove with:
   `sudo rm /usr/lib/i386-linux-gnu/libopenxr_loader.so*`

6. **32-bit Monado build tree**:
   `rm -rf /home/vl/Dev/vr/monado/build32`

7. **xrizer build artifacts**:
   ```
   cd /home/vl/Dev/vr/xrizer && cargo clean
   ```
   Remove any surviving cross symlinks in `bin/` and `bin/linux64/`.

8. **Tmp diagnostic scripts**:
   `rm -f /tmp/xr-diag.sh /tmp/setvr-reg.sh /tmp/setvr-reg2.sh /tmp/dlprobe32 /tmp/dlprobe64`
