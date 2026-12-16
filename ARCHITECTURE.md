# vcamdebug-msd — architecture & how it works

A `mediaserverd`-side **virtual camera** for iOS, for developers to test their own camera
apps against arbitrary media (local video or a live NDI feed) without a physical camera rig.
It injects into `mediaserverd`, intercepts every camera frame at Apple's private capture
pipeline, and overwrites the pixel content **in place** — so from any consumer's point of
view (preview layer, photo/video capture, a data output, a third-party app) the system
camera is simply showing your clip, at the right size, format, and frame rate.

Target: iOS 15–16.x, arm64e, **RootHide** (Dopamine) rootless jailbreak.
Build & install specifics live in [`BUILD.md`](BUILD.md). This document is the design.

---

## 1. The injection point

Everything hangs off one hook. `mediaserverd` runs Apple's CMCapture graph; every camera
frame is delivered to consumers through:

```
-[BWNodeOutput emitSampleBuffer:]
```

`Tweak.xm` is a constructor (`%ctor`) that loads **only inside `mediaserverd`**
(filtered by `vcamplus-msd.plist` → `Executables = mediaserverd`; it never touches
SpringBoard, UI apps, or WebContent). It swizzles every `BWNodeOutput` subclass that
implements `emitSampleBuffer:` via `MSHookMessageEx`.

In the hook, for each outgoing sample buffer:

1. **Recorder tap** — `VCamRecorder observeSampleBuffer:` sees the *real* camera frame
   first (before replacement), for the optional HEVC recording feature. One atomic load
   when disarmed, so it's free on the hot path.
2. **Gate** — `VCamCore isEnabled` (a single relaxed atomic). If off, call the original
   and return. This is the overwhelmingly common path and must stay cheap.
3. **Replace** — `VCamCore replaceInPlace:` overwrites the sample buffer's `CVPixelBuffer`
   content, preserving its format, timing, attachments, and backing `IOSurface`, then the
   original selector runs and delivers the (now replaced) buffer downstream.

Because the replacement is **in place** on Apple's own buffer, every downstream path
(preview, capture, data outputs) gets it with the correct metadata — no new buffers are
handed to the capture graph.

### Emit fan-out (important mental model)

`mediaserverd` fans **each** camera frame to several `BWNodeOutput` surfaces
(preview + capture + any data outputs) — typically ~2–5. So the hook fires ~2–5× per
real frame, and at 30 fps capture the emit rate is ~60–150 calls/sec. Each distinct
destination (size × pixel format) is a **geometry**; the processor renders per geometry and
the emit path copies the right rendered frame into each surface. Aggregate counters
therefore sum across surfaces — always reason per-geometry when diagnosing.

---

## 2. Components

| File / dir | Role |
|---|---|
| `Tweak.xm` | `%ctor` in mediaserverd; installs the `emitSampleBuffer:` swizzles; wires Darwin-notification control; writes the load banner. |
| `VCamCore.{h,m}` | Singleton coordinator. `isEnabled` gate, `replaceInPlace:`, the render pump (60 Hz timer), config/activation handling, the stats + rolling-log writers. |
| `VCamFrameSource.h` | Protocol a frame source implements: `latestFrameRetained`, `latestFrameID`, `copyFrameAhead:no:time:`, `currentPlayhead`. Lets `VCamCore` treat the mp4 player and the NDI source identically. |
| `LocalVideoPlayer.{h,m}` | Local-mp4 source. Background decode-ahead ring on a **monotonic cross-loop timeline**; seamless looping; per-loop content census. |
| `NDIShmSource.{h,m}` | Live source. Reads the NDI daemon's shared-memory frame ring (UYVY) and republishes each frame as an IOSurface-backed `CVPixelBuffer`. |
| `GPUImageProcessor.{h,m}` | The renderer. Per-geometry ready-rings; VTPixelTransfer fast path; CoreImage fallback; **rotate-once**; the fast/slow render scheduler; `copyFrameForPlayhead:` (the emit-side copy). |
| `VCamRecorder.{h,m}` | Read-only HEVC recorder of the real camera feed (largest geometry), Darwin-note controlled. |
| `common/VCamNDIShared.h` | Shared ABI (mmap layout, seqlock, demand signal) between the NDI daemon and the tweak. |
| `VCamNDId/` | Standalone LaunchDaemon: receives the NDI stream and publishes UYVY frames into the shared-memory ring. |
| `VCamControl/` | On-device app: pick source clip / mode / rotation, enable/disable, view the log. |
| `VCamHUD/` | **Floating control HUD** (`com.vcamplus.hud`): a SpringBoard-side translucent 3×3 button grid (pan / zoom / freeze / power / reset) that posts the Darwin notifications below. No injection into the app under test; the app can't see it (separate process, window-server composited). See §3f. |
| `VCamActivator/` | libactivator action to toggle the vcam. |
| `VCamRecCC/` | Control Center toggle module for the recorder. |
| `CamProbe/` | Diagnostic consumer app: opens the camera, measures delivered vs **distinct** (pixel-hashed) frame rate, repeats, drops, stutter. Ground truth for "what a real app sees." |
| `SIMProbe/` | Unrelated to the camera pipeline: a **SIM/cellular-identity probe** (`com.borisb.simprobe`). Gathers every SIM value the device exposes — ICCID, IMSI, phone number, carrier/MCC-MNC, radio tech — each labelled by the access tier a normal sandboxed app would have (public CoreTelephony vs framework-randomized placeholder vs root-only CommCenter/MobileGestalt). On-device privacy research. |

---

## 3. The frame pipeline

```
          decode / receive            render (GPU)                 emit (hot path)
 source ─────────────────▶ frame ───────────────▶ per-geometry ───────────────▶ CVPixelBuffer
 (mp4 / NDI)   ring        (420f)   ready-rings     (VT or CI)     copy by          in Apple's
                                   tagged by timeline time         playhead         sample buffer
```

Three decoupled stages, each on its own queue, so a slow GPU render can never block
mediaserverd's emit thread (which would stutter the whole camera system):

### 3a. Source → decode-ahead ring (`LocalVideoPlayer`)

- Decodes the clip to **420f** (`kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`) — far
  cheaper to produce and ~2.7× smaller than BGRA, so the ring pins ~50 MB, not ~130 MB,
  inside mediaserverd. The GPU does the final format conversion downstream.
- Each decoded frame is tagged with a presentation time on a **monotonic timeline that
  continues across loops** (loop N's frames follow loop N-1's with no gap), plus a
  monotonic frame number used as the downstream cache id.
- The decoder paces itself to realtime and stays a small bounded **lead** (`kLeadSeconds`,
  0.12 s) ahead of the playhead — enough buffer around the playhead without reading the
  whole file at once (`VP_RING` = 16 slots).
- **Seamless looping:** `AVAssetReader` is one-shot (needs a fresh reader per loop), and
  building one stalls ~0.1–0.4 s. So the *next* loop's reader is built **off the decode
  thread** (`primeNextReader` on a serial prime queue) well before EOF; at the seam the
  swap and first read are instant and the decode thread never pauses. This removed the
  "repeat burst at loop restart" class of stutter.

### 3b. Render pump → per-geometry ready-rings (`GPUImageProcessor`)

- `VCamCore` runs a **60 Hz render timer** on a background queue. Each tick pulls the frame
  for `playhead + kVCamRenderLeadSec` (0.05 s render-ahead) and, only if the source frame
  number changed, calls `renderSource:`.
- `renderSource:` renders that one source frame into the **next ready-ring slot of every
  active destination geometry**, tagging each slot with its timeline time. A geometry is
  "active" if the emit path touched it within 2 s; rings idle > `kVCamGeomIdleFreeSec`
  (3 s) have their buffers freed (counters kept) so a backgrounded app's dead surfaces
  don't pin memory. `VCAM_READY_RING` = 6 slots per geometry.
- **Two render paths:**
  - **VT (fast, ~1–2 ms):** `VTPixelTransferSession` does hardware scale + pixel-format
    convert, crop-to-fill. Used whenever there is no rotation (or the source was already
    rotated — see 3d).
  - **CoreImage (slow, ~8–14 ms):** fallback for a dst format VT rejects (e.g. the private
    `pf20`/`p420` preview surfaces) or, historically, rotation.
- **Scheduler (fast/slow partition):** fast (VT-capable) geometries render **every** source
  frame unconditionally — they're cheap and must stay at full rate. Slow (CoreImage-only)
  geometries share the leftover per-frame budget (`kVCamRenderBudgetSec`, 0.022 s)
  round-robin, with at least one guaranteed per pass so none starves forever. This replaced
  an older scheme where one slow CoreImage surface ate the whole budget and starved a
  VT-friendly consumer down to ~15 fps.

### 3c. Emit → copy by playhead (`copyFrameForPlayhead:`)

- On the emit hot path, for the requesting geometry, select the ready-ring slot whose
  timeline time is the greatest `rt <= playhead` (newest-first scan) and **CPU-memcpy** it
  into the destination buffer — microseconds, never blocks.
- The consumer is **not** handed "the latest frame"; it gets the frame whose timeline
  interval contains the current playhead (wall-clock since playback anchored). So each
  source frame is shown for a consistent span regardless of how the decode, render-pump,
  and camera clocks drift against each other. **This is what kills phase-beat stutter**
  (the jitter you get from "show whatever was published last").

### 3d. Rotation — rotate once, not per geometry

Rotation (`rotation` config key, degrees) is a single global applied identically to every
geometry. VT cannot rotate, so rotation forces the CoreImage path — and under the per-frame
render budget, three independent 1080p CoreImage rotations don't fit, starving the large
consumer geometries (they rendered at only 10–20 fps while a tiny preview surface ate a full
30). Fix: when rotating, rotate the source **once** per frame into a shared 420f intermediate
(`rotatedSource:rot:`), then every geometry takes the **fast VT path** from that pre-rotated
source. `N×(rotate+scale ≈24 ms)` becomes `1×rotate (~8 ms) + N×VT (~5 ms)`, so all
geometries render at 30 again. Fully gated on `rotation != 0`; the non-rotated path is
untouched, and it falls back to per-geometry CoreImage if the one-time rotate fails.

### 3e. Media transform (zoom / pan / freeze / background)

A global transform the HUD drives live (also settable in `vcam_msd.plist`):
- **zoom** — `1.0` = crop-to-fill (default); `<1` shrinks the media so the margins show the
  **background** (black, or a configured image scaled to cover); `>1` crops in further.
- **pan** — `panX`/`panY` in `[-1,1]` shift the media's center by up to half a frame (+x right,
  +y up).
- **freeze** — the render pump stops advancing; the ready-ring's newest slot stays put, so every
  emit keeps copying that same frame (`copyFrameForPlayhead` clamps to newest). The decoder keeps
  running; unfreeze resumes live.

Perf model mirrors rotation: an **identity** transform (zoom 1, pan 0) keeps the fast VT path
untouched; any non-identity value routes **all** geometries through CoreImage (VT can't
zoom/pan/letterbox), and `renderGeom` both skips VT and avoids mislabeling a geometry's
VT-capability while the transform is active. So pan/zoom costs the CoreImage path *while engaged*
(fine for deliberate debugging); turning it back to identity restores full VT throughput.

### 3f. NDI source (`NDIShmSource` + `VCamNDId`)

For a live feed, a standalone LaunchDaemon (`VCamNDId`) runs the NDI receiver (it can't live
in mediaserverd) and publishes frames into a MAP_SHARED ring (`common/VCamNDIShared.h`):
a 4 KiB header + 3 UYVY slots, guarded by a **seqlock** (even/odd `frameSeq`) with triple
buffering so the read slot is never the write slot. NDI is requested as `fastest` (UYVY
4:2:2, native) and published unchanged — requesting NV12/BGRA made the A11 convert inline and
starved NDI's network thread. A **demand signal** (`vcam_ndi_demand` mtime, refreshed by
mediaserverd while a camera session is live) lets the daemon keep mDNS discovery warm but
only hold the bandwidth-heavy receiver open while a consumer is actually watching.
`NDIShmSource` maps the ring read-only and copies the latest UYVY slot into an
IOSurface-backed `CVPixelBuffer` so VT accepts it — then it's just another `VCamFrameSource`.

---

## 4. Configuration, activation & control

**Activation (real rootfs paths, not jbroot — mediaserverd can read DCIM directly):**
- `/var/mobile/Media/DCIM/vcam_msd_active` — empty flag file; present = enabled.
- `/var/mobile/Media/DCIM/vcam.mp4` — default source clip.

**Config plist** `/var/mobile/Media/DCIM/vcam_msd.plist` (re-read on the `.reload` note):
| Key | Meaning |
|---|---|
| `source` | Absolute path to the source clip (overrides the default `vcam.mp4`). |
| `mode` | `"ndi"` for the live NDI source; file/absent = local mp4. |
| `rotation` | Degrees (0/90/180/270) applied to the source. |
| `zoom` / `panX` / `panY` | Media transform (see §3e). Only axes present here override live HUD state. |
| `bgImage` | Path to the fill image for zoomed-out margins (absent/empty = black). |

**Darwin notifications** (so the control app / activator / CC toggle / **floating HUD** steer the
tweak without touching the pipeline): `com.vcamplus.msd.enable` / `.disable` / `.toggle` /
`.reload` (re-read config + restart source) / `.render` / `.stats` / `.control`. HUD transform
notes: `.panUp` / `.panDown` / `.panLeft` / `.panRight` / `.zoomIn` / `.zoomOut` / `.freeze`
(toggle) / `.reset`. HUD self: `com.vcamplus.hud.toggle` (collapse/expand the grid). Recorder:
`com.vcamplus.rec.start` / `.stop` / `.toggle`.

---

## 5. Diagnostics (no host needed)

All written to DCIM so you can pull them over any file transfer.

### `vcam_msd_stats.txt` (rewritten every 5 s) — point-in-time health
Injection OK: `installState=3`, `installSubclassHits>=1`, `emitHookEverFired=1`. Replacing:
`enabled=1`, `playerStarted=1`, `hitTotal`/`vtSuccess` climbing, `lastDst=` showing real
WxH/format. Plus the per-geometry `geometryReport` (cumulative emits / delivered-distinct /
renders / VT / CI per geometry).

### `vcam_msd_log.txt` (rolling, 1 line/sec) — the time series
The main line:
```
HH.MM.SS  file WxH 'fmt'  decodeFps=.. cDist/s=.. contentFps=.. eDist/s=.. renderFps=.. emitFps=..  ring=N ur/s=.. seams=N rndUs=.. rot=N° ciFps=N
```
| Field | Meaning |
|---|---|
| `decodeFps` | frames decoded **into the ring** / sec (true decode throughput). |
| `cDist/s` | source frames that actually **changed content** / sec (pixel-hash). Distinct-by-**content**. |
| `contentFps` | distinct source frame **numbers** selected / sec. Distinct-by-**number**. |
| `eDist/s` | distinct frames actually **delivered** to emits / sec (summed over geometries). |
| `renderFps` | GPU renders / sec (summed over geometries). |
| `emitFps` | hook calls / sec (≈ frame rate × fan-out). |
| `ring` | frames buffered (0..16). `ur/s` = playhead-outran-newest underruns/sec (should be 0). |
| `seams` | loop seams crossed. `rndUs` = mean render time (µs). `rot` / `ciFps` = rotation° / CoreImage renders/sec. |

Key insight the two "distinct" measures encode: if `contentFps=30` but `cDist/s<30`, the
clip itself carries duplicate-content frames (same pixels under different frame numbers) —
not a pipeline bug. If both are 30 but a consumer still repeats, the loss is downstream of
the source.

**`CLIP` census line** (once per loop): `frames / distinct (% unique, dupes) dur=..s
tailStatic=..s longestStatic=..s @ clip[a..b]s` — whether the clip has duplicate-content
frames and exactly where (e.g. a static tail), which the number-based counters can't see.

**`GEOM` line** (per second): per live geometry, `WxH'fmt'<vt|ci> deliv=.. rend=.. emit=..`
— `deliv` is distinct frames that geometry's emit actually showed (its own consumer content
fps). A geometry whose `deliv` sits below `cDist/s` is dropping frames on its own render/copy
path (this is how the rotated-CoreImage starvation was localized).

### Cam Probe (`CamProbe/`)
A consumer app that opens the camera and reports, per second: `contentFps` (pixel-hash
**distinct** — what the eye sees), `deliverFps` (callback rate), `distinct`/`repeats`/`drops`,
`stut`, and the live WxH/pixel format. This is the ground-truth "what a real app sees";
`repeats` cumulative and **flat** (not climbing) = clean; a single startup repeat is normal.

---

## 6. Key tuning constants

| Constant | File | Value | Why |
|---|---|---|---|
| `kLeadSeconds` | LocalVideoPlayer | 0.12 s | decode-ahead lead over the playhead |
| `VP_RING` | LocalVideoPlayer | 16 | decode ring size (must exceed the lead) |
| `kVCamRenderLeadSec` | VCamCore | 0.05 s | render-ahead so the needed frame is ready before emit asks |
| `kVCamRenderBudgetSec` | GPUImageProcessor | 0.022 s | per-frame budget shared by slow (CoreImage) geometries |
| `VCAM_READY_RING` | GPUImageProcessor | 6 | rendered-frame slots per geometry |
| `kVCamGeomIdleFreeSec` | GPUImageProcessor | 3 s | free a geometry's ring buffers after it stops emitting |

---

## 7. Known limits

- **Source orientation:** clips carry a rotation matrix the decoder ignores (decodes stored
  pixels). Either bake rotation into the pixels when encoding, or set the `rotation` config
  key (which now uses the efficient rotate-once path).
- **Aspect:** a single fixed crop-to-fill scale (no letterbox/offset controls); match source
  aspect to the consumer geometry.
- **CPU:** heavy multi-geometry use at 1080p can approach ~1 core and may stress the
  mediaserverd watchdog on weaker devices; 960-wide is the comfortable target.
- **STRONG integrity / attestation** is irrelevant here (iOS), but note this tweak requires a
  RootHide jailbreak and a mediaserverd restart to load (a respring does not reload it).
