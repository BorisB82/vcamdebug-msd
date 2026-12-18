# vcamdebug-msd

A `mediaserverd`-side **virtual camera** for iOS (RootHide / Dopamine), so developers can
test their own camera apps against arbitrary media — a local video clip or a live NDI feed —
without a physical camera rig. It intercepts every camera frame at Apple's private capture
pipeline and overwrites the pixel content **in place**, so any consumer (preview, photo/video
capture, data outputs, third-party apps) sees the system camera showing your clip at the
correct size, pixel format, and frame rate.

`vcamplus-msd` injects **only** into `mediaserverd` and swizzles
`-[BWNodeOutput emitSampleBuffer:]` on Apple's CMCapture graph — every camera frame passes
through that selector before delivery, so one hook covers the whole system. It does not touch
SpringBoard, UI processes, or WebContent.

## Documentation

- **[ARCHITECTURE.md](ARCHITECTURE.md)** — how it works: the injection point, the
  decode → render → emit pipeline, the monotonic-timeline playhead model, the VT/CoreImage
  renderer and rotate-once path, the NDI shared-memory source, configuration & control, and
  the full diagnostics reference (stats file, rolling log fields, `CLIP`/`GEOM` lines, Cam Probe).
- **[BUILD.md](BUILD.md)** — build (GitHub Actions) & install (Sileo), activation, source-video
  constraints, and verification.
- **[ROADMAP.md](ROADMAP.md)** — what's done, what's built-but-untested (the HUD + transform), and
  what's designed but not yet built (per-device licensing, SIMProbe EID, iOS 17 port validation).

## Quick start

1. Build via GitHub Actions and install the `vcamplus-msd-roothide-deb` with Sileo (see
   [BUILD.md](BUILD.md)). **Restart `mediaserverd`** (reboot or `killall mediaserverd`) — a
   respring does not reload it.
2. Put a clip at `/var/mobile/Media/DCIM/vcam.mp4` and create the enable flag
   `/var/mobile/Media/DCIM/vcam_msd_active`. Open a camera app.
3. Verify via `/var/mobile/Media/DCIM/vcam_msd_stats.txt` and watch
   `/var/mobile/Media/DCIM/vcam_msd_log.txt`. Delete the flag to disable.

Optional runtime config in `/var/mobile/Media/DCIM/vcam_msd.plist`:
`{ "source": "/path/clip.mp4", "mode": "ndi", "rotation": 90 }` (re-read on the
`com.vcamplus.msd.reload` notification).

## Components

`VCamCore` (coordinator + render pump) · `LocalVideoPlayer` (decode-ahead ring, seamless
looping) · `GPUImageProcessor` (per-geometry VT/CoreImage renderer, rotate-once) ·
`NDIShmSource` + `VCamNDId` (live NDI via shared memory) · `VCamRecorder` (HEVC capture of the
real feed) · `VCamControl` (on-device app) · `VCamActivator` (libactivator) · `VCamRecCC`
(Control Center toggle) · `CamProbe` (diagnostic camera consumer). `SIMProbe` is a
standalone SIM/cellular-identity privacy probe, unrelated to the camera pipeline. See
[ARCHITECTURE.md](ARCHITECTURE.md) for each.
