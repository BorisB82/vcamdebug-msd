# vcamdebug-msd — roadmap & planned work

Status of what's built, what's built-but-untested, and what's designed but not yet implemented.
Written 2026-12-18, at the point of moving development from Windows to macOS. The repo is the
single source of truth; nothing needed to build lives only on the old machine (NDI lib is vendored
as a real gzipped blob — see `BUILD.md` / `third_party/NDI/README.md`).

Design rationale for the items below lives in the git history and in the conversation that produced
them; this file is the actionable summary.

---

## Legend
- ✅ **Done** — shipped, built green, (mostly) validated on device.
- 🟡 **Built, UNTESTED** — code is in and compiles green via Actions, but never run on a device.
- 📐 **Designed, not built** — we agreed the approach; no code yet.
- 🧭 **Deferred** — separate effort, tracked elsewhere.

---

## 🟡 Floating HUD + media transform — BUILT, NOT YET TESTED ON DEVICE

Shipped in msd `0.9.23` + new package `com.vcamplus.hud 0.1.0` (commit `b983991`; baseline before
it is tag `v0.9.22-working`). Both build green. **Flash the HUD and the 0.9.23 msd together.**
First on-device session must verify these — each has a known likely fix if it's wrong:

1. **Does the HUD window appear?** It's created ~4s after SpringBoard launch and retries scene
   attach for 10s (`VCamHUD/Tweak.xm` → `VHInstall` / `activeScene`). If it never shows, the
   window→`UIWindowScene` attachment timing is the suspect — the fix is to hook a later SpringBoard
   lifecycle point or re-resolve the foreground scene on first camera open.
2. **Pan direction** — `panUp` currently does `panY += step` and the CoreImage transform treats
   `+y = up` (CI origin is bottom-left). If up/down or left/right feel inverted, flip the sign in
   `VCamCore.m` `registerControlNotifications` (one line per axis).
3. **Feel / step sizes** — `kVCamPanStep = 0.05`, `kVCamZoomStep = 0.10` (both in `VCamCore.m`).
   Retune after trying.
4. **Background fill** — zoomed out (`zoom<1`) the margins are black, or the image at `bgImage` in
   `vcam_msd.plist` (scaled to cover). Confirm the image path loads.
5. **Perf sanity** — while transforming, the `GEOM` rolling-log line should show geometries on `ci`;
   after reset (identity) they return to `vt` at full rate. Identity must be byte-identical to
   `0.9.22` (the fast VT path is untouched when zoom=1/pan=0).

HUD layout (`VCamHUD/Tweak.xm`):
```
[ –  ] [ ↑ ] [ + ]     zoom-out · pan-up · zoom-in
[ ← ] [ ⏯ ] [ → ]     pan-left · freeze(toggle) · pan-right
[ ⏻  ] [ ↓ ] [ ↺ ]     enable/disable(toggle) · pan-down · reset
```
Drag to move; long-press to collapse to a puck; `com.vcamplus.hud.toggle` collapses/expands it.

---

## 📐 Per-device licensing / access control — DESIGNED, NOT BUILT

Goal: keep the tool inside the closed research circle — not easily shared without approval. Fully
offline, 1-month expiry, "good enough" obfuscation (accept that a determined RE with root can patch
anything; stop casual sharing and trivial/AI cracking).

**Approach (two separate threats):**

1. **Unforgeable keys (strong) — asymmetric signatures.**
   - Generate an **Ed25519** keypair on the Mac. The **private key is the keygen and never ships.**
     The app embeds only the **public key**.
   - A license = a signed blob `{ deviceId, issued, expiry, tier }`, verified offline with the
     embedded public key. Reading the whole app can't mint keys (no private key present) — so there
     is *no* crackable keygen, unlike classic symmetric schemes.
   - **Device binding:** sign against a stable hardware id. On jailbreak, read the real serial/UDID
     via **MobileGestalt** (`MGCopyAnswer` — already used in `SIMProbe/SNProbe.m`). A key minted for
     device A simply fails on device B, so sharing the `.deb` + key does nothing.
   - **Expiry:** `expiry` in the payload; reject when `now > expiry`. Anti-rollback: persist the
     max-seen timestamp in the keychain and refuse if the clock jumps backward (low risk in the
     circle, but cheap).

2. **Resist binary patching (slows only) — defense in depth.**
   - **Biggest lever:** don't gate on a boolean. Derive a symmetric key from the license and
     **decrypt something the app actually needs** (a core function body, or a required asset), so
     patching the check yields a broken app, not a bypass.
   - Light compiler obfuscation on the license paths (string encryption, control-flow flattening via
     o-mvll/Hikari for the dylib), a self-integrity hash of the Mach-O, a cheap anti-debug
     (`ptrace`/sysctl). None stops an expert with root — just the casual case.

**Deliverables when built:**
- `tools/keygen/` — a small macOS CLI (Swift or C): `keygen --device <id> --days 30` → signed token.
  Holds the private key (keep it OUT of the repo; store in a password manager / separate secure
  location).
- In-app/in-tweak verifier (Ed25519 verify against embedded public key).
- License transport — **decide:** a `vcam_license` file in DCIM (easy) vs paste-in the control app.
  Flow: member's app shows its device id → sent to you → you mint a token → they install it.

**Open decision:** where the license lives (DCIM file vs control-app paste), and how much of threat
#2 to implement (recommended minimum: device-bound Ed25519 + encrypt one required asset).

---

## 📐 SIMProbe: add the EID row — DESIGNED, SMALL

`SIMProbe/SNProbe.m` already harvests ICCID/IMSI from CommCenter. Add the **EID** (32-digit eUICC
id) — the one identifier unique to eSIM — in the `SNTierRoot` section, harvested from the same
CommCenter/CoreTelephony private surface. Completes the "what's eSIM-only, and can an app see it?"
comparison (answer: no — EID is MDM/carrier-entitlement/root only, same bucket as ICCID/IMSI).

---

## 📐 iOS 17 / newer-device port validation — DESIGNED

iPhone 11 (A13) is jailbreakable up to iOS 18.7.1 (and 26.0.1) via Dopamine 3.0 — the jailbreak is
**not** the blocker. The real work is validating the hook on newer iOS:

1. **Static (no jailbreak needed):** download the iOS 17 **IPSW**, extract the `dyld_shared_cache`,
   and class-dump **`BWNodeOutput`** to confirm `-emitSampleBuffer:` still exists and is still the
   per-frame fan-out point. Do this on the Mac before touching a device — it answers "does the code
   port" without jailbreaking the trusted iPhone 11.
2. **Dynamic:** on a jailbroken 17 device, install and confirm via `vcam_msd_stats.txt`
   (`installState=3`, `installSubclassHits>=1`, `emitHookEverFired=1`). Match the packaging scheme to
   the jailbreak (Dopamine is rootless/roothide).
3. **Arch:** iPhone 11 is arm64e like iPhone X — no slice change.

Expectation: iOS 15–16 on iPhone 11 ≈ near-drop-in; iOS 17/18 likely works but needs the hook
re-validated (~a couple hours).

---

## 🧭 Android port — DEFERRED (separate thread)

Tracked in memory (`vcamdebug-android-port`). Device **bangkk** (Moto G84 5G, A13-equivalent),
**LineageOS** base (officially supported), **SukiSU/KernelSU** root. Note for the HUD: Android has a
real **`SYSTEM_ALERT_WINDOW`** "draw over other apps" permission, so the floating control there is a
normal app overlay — no SpringBoard-equivalent injection needed (unlike iOS). Play Integrity: the
unlocked bootloader (needed for root) caps it at BASIC/DEVICE, same as rooted stock — not a ROM cost.

---

## Reference: current package versions
- `com.vcamplus.msd` **0.9.23** — the tweak (transform + freeze + HUD notes + rotate-once + diagnostics)
- `com.vcamplus.hud` **0.1.0** — floating control grid (NEW, untested)
- `com.vcamplus.control`, `.ndid`, `.activator`, `.reccc`, `com.borisb.simprobe`, CamProbe — see `ARCHITECTURE.md`
