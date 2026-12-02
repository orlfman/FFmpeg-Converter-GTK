# Collage image format and quality settings (PNG, JPEG, JPEG XL)

Status: implemented in TASK-20261201-collage-formats.
Date: 2026-12-01, America/Phoenix (UTC−07:00).
Agent: Gemini (Gemini 4 Neon).
Task: `TASK-20261201-collage-format-plan`.
Source baseline: `main` at `ece8fca` plus uncommitted local changes (including `CollageSize.UHD_8K`).

## Goal

Allow the user to choose the output image format and format-specific quality /
compression settings for 4×3 video collages from **Preferences → General →
Generated Outputs**, supporting:

- **PNG** (`.png`) — default, lossless, preserves current shipped behavior on upgrade
- **JPEG** (`.jpg`) — widely compatible, much smaller files (especially at 4K and 8K)
- **JPEG XL** (`.jxl`) — modern high-efficiency format supporting lossless and
  visually lossless encoding (and >8-bit sources) when the configured FFmpeg
  includes `libjxl`

The chosen format and quality settings apply consistently across every collage path:

1. Post-encode sidecar in single-file conversions (`ConversionRunner`)
2. Post-encode sidecar in folder/bulk conversions (`BulkConversionController` + `ConversionRunner`)
3. Post-export sidecar in Crop & Trim (`TrimRunner`)
4. Standalone **Generate Collage** window (`CollageWindow` + `CollageRunner`)

## FFmpeg Encoder Capabilities vs GIMP Options (Verified Locally)

Collages are encoded by FFmpeg's built-in `png` and `mjpeg` encoders and its
optional `libjxl` encoder, rather than GIMP's `libpng` / `libjpeg-turbo` /
direct `libjxl` plugins. Every option below was checked against FFmpeg on this
machine so the UI exposes only controls that actually change FFmpeg's output:

| Format | GIMP option | FFmpeg support & exact behavior | Agreed design |
| --- | --- | --- | --- |
| **PNG** (`png`) | Compression level `0–9` | **Exact match.** `-c:v png -compression_level <0..9>` works natively (tested: 170 KB at `0` vs 19 KB at `9` on a synthetic clip). Always lossless; higher = smaller file, slower encode. | **Compression Level** `0–9`, default `6` (zlib default). |
| **JPEG** (`mjpeg`) | Subsampling `4:2:0`, `4:4:0`, `4:2:2`, `4:4:4` | **Partial match — no 4:4:0.** FFmpeg's `mjpeg` supports `yuv420p` (4:2:0), `yuv422p` (4:2:2), and `yuv444p` (4:4:4) with `-color_range pc` (verified: produces `yuvj420p`/`yuvj422p`/`yuvj444p` with no deprecation warning). `yuvj440p` is **unsupported** and FFmpeg silently falls back to `yuvj444p`. | **Chroma Subsampling**: `4:2:0`, `4:2:2`, `4:4:4` (default `4:2:0`). Omit `4:4:0`. |
| **JPEG** (`mjpeg`) | Quality `1–100%` | **Different scale.** FFmpeg's `mjpeg` has no 1–100% parameter; it takes an integer quantizer `-q:v` from `2` (highest quality) to `31` (most compressed). Verified that fractional values (e.g. `2.5` vs `3`) quantize to integer steps (`8471` bytes for both). | Native FFmpeg **Quality (`-q:v`)** integer `2–31` (lower = higher quality, default `2`). |
| **JPEG XL** (`libjxl`) | Lossless toggle | **Exact match.** `-c:v libjxl -distance 0` writes mathematically lossless JXL (verified). | **Lossless** switch (default off). When enabled, pass `-distance 0` and disable the Compression control. |
| **JPEG XL** (`libjxl`) | Speed: `falcon`, `hare`, `kitten` | **Supported via `-effort 1–9`.** `libjxl` defines nine named effort levels (`1` Lightning through `9` Tortoise, default `7` Squirrel). Verified `-effort 3`, `7`, `8` all work in FFmpeg. | **Speed (Effort)** dropdown with **all 9** libjxl levels (`1` Lightning through `9` Tortoise), default `7` Squirrel. |
| **JPEG XL** (`libjxl`) | Compression slider `1–15` | **Supported via `-distance`.** FFmpeg `libjxl` accepts float Butteraugli `-distance` from `0.0` (lossless) to `15.0` (verified: `0.5` → 10.3 KB, `1.0` → 10.0 KB, `2.0` → 7.3 KB, `15.0` → 2.9 KB). Lower = higher quality; `1.0` is libjxl's visually lossless default. | **Compression (Distance)** control from `0.5` to `15.0` in `0.5` steps (default `1.0`, visually lossless). Disabled while Lossless is on. |

## Design & Implementation Plan

### 1. Data model (`src/util/constants.vala`)

Add enums and a small immutable-friendly settings snapshot beside `CollageSize`:

- **`CollageFormat`**: `PNG`, `JPEG`, `JXL`
  - `to_string ()`: `"png"`, `"jpeg"`, `"jxl"`
  - `from_string (val)`: `"png"` (and fallback), `"jpeg"` / `"jpg"`, `"jxl"`
  - `extension ()`: `"png"`, `"jpg"`, `"jxl"`
  - `get_label ()`: `"PNG"`, `"JPEG"`, `"JPEG XL (JXL)"`
  - `get_short_label ()`: `"PNG"`, `"JPEG"`, `"JXL"`
  - `get_description ()`: concise one-line summary per format
  - `all ()`: `{ PNG, JPEG, JXL }`
- **`CollageJpegSubsampling`**: `YUV420`, `YUV422`, `YUV444`
  - `to_string ()`: `"420"`, `"422"`, `"444"`
  - `from_string (val)`: `"420"` (and fallback), `"422"`, `"444"`
  - `pixel_format ()`: `"yuv420p"`, `"yuv422p"`, `"yuv444p"` (paired with `-color_range pc`)
  - `get_label ()`: `"4:2:0 (Smallest)"`, `"4:2:2 (Balanced)"`, `"4:4:4 (Sharpest Color)"`
  - `all ()`: `{ YUV420, YUV422, YUV444 }`
- **`CollageJxlSpeed`** (all 9 official `libjxl` effort levels):
  - `LIGHTNING` (`1`, `"Lightning (1 — Fastest)"`), `THUNDER` (`2`, `"Thunder (2)"`),
    `FALCON` (`3`, `"Falcon (3 — Fast)"`), `CHEETAH` (`4`, `"Cheetah (4)"`),
    `HARE` (`5`, `"Hare (5 — Balanced)"`), `WOMBAT` (`6`, `"Wombat (6)"`),
    `SQUIRREL` (`7`, `"Squirrel (7 — Default)"`), `KITTEN` (`8`, `"Kitten (8 — Slow)"`),
    `TORTOISE` (`9`, `"Tortoise (9 — Slowest)"`).
  - Helpers: `to_effort ()`, `from_effort (int)` (clamped `1..9`, default `SQUIRREL`),
    `get_label ()`, `all ()`.
- **`CollageOutputSettings`** (lightweight value/object holder):
  - `CollageSize size = CollageSize.FHD_1080`
  - `CollageFormat format = CollageFormat.PNG`
  - `int png_compression_level = 6` (`0..9`, clamped)
  - `int jpeg_quality = 2` (native FFmpeg `-q:v`, `2..31`, clamped; lower = better)
  - `CollageJpegSubsampling jpeg_subsampling = CollageJpegSubsampling.YUV420`
  - `bool jxl_lossless = false`
  - `int jxl_effort = 7` (`1..9`, clamped; default `7` = Squirrel)
  - `double jxl_distance = 1.0` (`0.5..15.0` in `0.5` steps, clamped; ignored when `jxl_lossless == true`)
  - `copy ()` helper so `ConversionRuntimeOptions`, `TrimRunner`, and
    `CollageRunner` snapshot all collage settings atomically in one object
    instead of threading seven separate arguments everywhere.

### 2. Persistent preferences & runtime snapshot

- **`src/app/app-settings.vala`**
  - Persist in the existing `[general]` group with safe defaults and clamping on load:
    - `collage_format = png` (`png|jpeg|jxl`)
    - `collage_png_compression = 6` (`0–9`)
    - `collage_jpeg_quality = 2` (`2–31`, native FFmpeg `-q:v`)
    - `collage_jpeg_subsampling = 420` (`420|422|444`)
    - `collage_jxl_lossless = false`
    - `collage_jxl_effort = 7` (`1–9`)
    - `collage_jxl_distance = 1.0` (`0.5–15.0`, step `0.5`, locale-independent formatting)
  - Add `snapshot_collage_settings ()` returning a `CollageOutputSettings` copy.
  - Reset all keys to their defaults in `reset_to_defaults ()`.
- **`src/app/converter.vala`**
  - Store `CollageOutputSettings collage_settings` (or keep `collage_size`
    synchronized/delegated for test compatibility) on `ConversionRuntimeOptions`,
    captured in `capture_current ()` and deep-copied in `copy ()`.
  - Ensures changing Preferences mid-conversion or mid-folder-batch never
    mutates an in-flight job's extension, size, or encoder parameters.

### 3. Shared path & FFmpeg argv helpers (`src/util/conversion-utils.vala`)

Update the shared collage helpers while keeping default parameters compatible
with existing callers:

- `build_collage_output_path (string output_path, CollageFormat format = CollageFormat.PNG)`
  - Produces `<stem>-collage.<format.extension ()>` (`.png`, `.jpg`, or `.jxl`).
- `resolve_collage_output_path (..., CollageFormat format = CollageFormat.PNG)`
- `resolve_collage_output_path_with_reserved (..., CollageFormat format = CollageFormat.PNG)`
- `build_collage_argv (..., CollageOutputSettings? collage_settings = null)` (or
  overload keeping the existing `CollageSize` signature delegating to it):
  - Shared across all formats: `build_collage_filter_complex (settings.size)`,
    `-map [outv]`, `-frames:v 1`, `-update 1`.
  - Format-specific encoder arguments appended before `-frames:v 1`:
    - **PNG:**
      `-c:v png -compression_level <0..9>`
    - **JPEG:**
      `-c:v mjpeg -pix_fmt <yuv420p|yuv422p|yuv444p> -color_range pc -q:v <2..31>`
      (using `-pix_fmt yuv420p/yuv422p/yuv444p` + `-color_range pc` avoids
      FFmpeg's deprecated `yuvj*` swscaler warning while writing standard
      full-range JPEG).
    - **JPEG XL:**
      - Lossless on: `-c:v libjxl -distance 0 -effort <1..9>`
      - Lossless off: `-c:v libjxl -distance <locale-independent "%.2f"> -effort <1..9>`
      (always format `-distance` via `ConversionUtils.format_ffmpeg_double ()`
      for locale-independent decimal points).

**Note on 10-bit / HDR sources:**
- For high-bit-depth video, the runner probes the source stream and requests
  `rgb48be` for PNG or `rgb48le` for JPEG XL. Sources with alpha use the
  corresponding `rgba64be` or `rgba64le` format.
- `mjpeg` automatically converts 10-bit input to 8-bit `yuvj420p` / `yuvj422p` /
  `yuvj444p` cleanly (verified locally).

### 4. Runtime `libjxl` capability detection (`src/util/ffmpeg-runtime-capabilities.vala`)

`png` and `mjpeg` are built into standard FFmpeg builds, whereas `libjxl` is an
optional compile-time library (`--enable-libjxl`). Per `AGENTS.md`, detect it at
runtime against the configured `ffmpeg_path`:

- Add a cached encoder capability probe (e.g. `get_jxl_encoder_capability ()`),
  keyed by `build_binary_cache_key (ffmpeg_path)` (path + size + mtime),
  mirroring `get_vmaf_capability ()`.
- Probe via `ffmpeg -hide_banner -encoders` (matching a video encoder entry for
  `libjxl`, not `libjxl_anim`) with the existing `CAPABILITY_PROBE_TIMEOUT_MS`
  timeout.
- **Preferences behavior (`SettingsDialog`):**
  - Probe `libjxl` asynchronously when the dialog opens and whenever `ffmpeg_path`
    changes.
  - If `JPEG XL (JXL)` is selected while the configured FFmpeg lacks `libjxl`,
    display an inline warning subtitle/row explaining that `libjxl` is missing
    in the configured FFmpeg binary. Keep the stored selection readable if the
    user temporarily tests another FFmpeg path.
- **Execution-time behavior (`CollageRunner`, `ConversionRunner`, `TrimRunner`):**
  - When `collage_format == CollageFormat.JXL` and `libjxl` is unavailable,
    report a clear, actionable message instead of a raw FFmpeg exit code.
  - Post-encode sidecar failures in `ConversionRunner` and `TrimRunner` never
    fail or discard the finished video encode.

### 5. Settings UI (`src/ui/settings-dialog.vala`)

Inside **Preferences → General → Generated Outputs**:

1. Generalize PNG-specific labels:
   - Group description: `"Optionally create a collage image sidecar from each newly encoded video. The size and format settings below also apply to Generate Collage in the main menu."`
   - Switch title: `"Generate 4-4-4 Collage Thumbnail"`
   - Switch subtitle: dynamically reflects the active extension (`output-name-collage.png` / `.jpg` / `.jxl`).
2. Add **`Collage Format`** (`Adw.ComboRow`) right below `Collage Size`:
   - Choices: `PNG`, `JPEG`, `JPEG XL (JXL)`.
   - Subtitle shows `format.get_description ()` (or the missing-`libjxl` warning
     when JXL is chosen on an FFmpeg without `libjxl`).
3. Add **format-specific quality rows** right below `Collage Format`, showing
   **only the rows for the currently selected format**:
   - **When PNG is selected:**
     - `Compression Level` (`Adw.SpinRow` or `Adw.ActionRow` + `SpinButton` / `Scale`, range `0–9`, default `6`, subtitle `"0 = fastest (uncompressed), 9 = smallest file — always lossless"`).
   - **When JPEG is selected:**
     - `JPEG Quality (q)` (`Adw.SpinRow` or `Adw.ActionRow` + `SpinButton`, range `2–31`, step `1`, default `2`, subtitle `"FFmpeg quantizer: 2 = highest quality, 31 = smallest file"`).
     - `Chroma Subsampling` (`Adw.ComboRow`: `4:2:0`, `4:2:2`, `4:4:4`, default `4:2:0`).
   - **When JPEG XL is selected:**
     - `Lossless` (`Adw.SwitchRow`, default off, subtitle `"Mathematically lossless output (ignores compression setting)"`).
     - `Speed` (`Adw.ComboRow`: all 9 libjxl levels, `Lightning (1 — Fastest)` through `Tortoise (9 — Slowest)`, default `Squirrel (7 — Default)`).
     - `Compression` (`Adw.ActionRow` with `Gtk.Scale` + value readout or `Adw.SpinRow`, range `0.5–15.0`, step `0.5`, default `1.0`, subtitle `"Butteraugli distance: 0.5 = near-lossless, 1.0 = visually lossless, 15.0 = smallest file"`, insensitive when `Lossless` is on).
4. **Visibility rule:** All collage option rows (`Collage Size`, `Collage Format`,
   and the active format's quality rows) are hidden while
   `generate_collage_thumbnail_switch` is off and shown when it is on, matching
   the existing `Collage Size` behavior and preserving
   `test_collage_size_row_follows_the_switch`.
5. Load all new controls in `load_from_settings ()`, save them in
   `save_to_settings ()`, and sync row visibility in one helper
   `sync_collage_controls_visibility ()`.

### 6. Runner, bulk & standalone window integration

Update every collage caller so no path still hardcodes `.png` or `"PNG"`:

- **`src/runners/conversion-runner.vala`**
  - Pass `runtime_options.collage_settings` to `resolve_collage_output_path ()`
    and `build_collage_argv ()`.
  - Update `[Collage]` log messages to use `collage_settings.format.get_short_label ()`.
- **`src/app/bulk-conversion.vala`**
  - Line 927 currently calls `ConversionUtils.build_collage_output_path (final_path)`
    without a format. Pass `settings.runtime_options.collage_settings.format` so
    staged `.jpg` / `.jxl` collages publish with their real extension instead of
    being renamed to `.png`.
- **`src/runners/trim-runner.vala`**
  - Snapshot `CollageOutputSettings` once when starting `generate_collages_for_outputs ()`
    (or on the main thread before spawning the trim thread) instead of reading
    `AppSettings` mid-loop.
  - Pass `collage_settings` to `resolve_collage_output_path_with_reserved ()`
    and `build_collage_argv ()`.
  - Replace hardcoded `"collage PNG"` / `"Collage PNG"` log and status wording
    with format-aware wording.
- **`src/runners/collage-runner.vala`**
  - Snapshot `CollageOutputSettings`, `ffmpeg_path`, `ffprobe_path`, and
    `overwrite_enabled` in `run ()` on the main thread before starting the
    worker thread.
  - Pass `collage_settings` to `resolve_collage_output_path ()` and
    `build_collage_argv ()`.
  - Check `libjxl` availability when `JXL` is selected; update `"PNG collage file"`
    error wording.
- **`src/ui/collage-window.vala`**
  - Update `refresh_size_description ()` to show size, format, and active
    quality summary (e.g., `"4×3 JPEG (4:2:0) — 3840 × 1620 image, from twelve 960 × 540 frames"`
    instead of hardcoded `"4×3 PNG"`).
  - In the `AppSettings.get_default ().settings_changed` handler, call **both**
    `refresh_size_description ()` and `update_output_preview ()`, passing
    `AppSettings.get_default ().collage_format` so an open `CollageWindow`
    immediately updates its previewed path extension (`.png` / `.jpg` / `.jxl`).

## Edge Cases & Compatibility

- **Upgrades:** Existing `settings.ini` files without the new keys default to
  `PNG` with `compression_level = 6`, preserving existing output filenames and
  behavior.
- **Overwrite protection & collision naming:** `clip-collage.png`,
  `clip-collage.jpg`, and `clip-collage.jxl` coexist independently; auto-rename
  follows the existing collision naming convention, for example
  `clip-collage-1.jpg` or `clip-collage-1.jxl`.
- **Locale-independent formatting:** JXL `-distance` must always format with
  `.` via `ConversionUtils.format_ffmpeg_double ()` (never locale `,`).
- **8K + JXL encode time:** At `7680 × 3240` (`UHD_8K`), `Kitten` (`-effort 8`)
  can take noticeably longer than `Falcon` (`3`) or `Hare` (`5`). Existing
  `ProcessRunner` cancellation stops FFmpeg cleanly if the user cancels.
- **Special characters in paths:** Filenames with spaces, quotes, and brackets
  continue passing through argument arrays unchanged.

## Verification & Regression Test Plan

Add tests in `tests/combine-window-state-test.vala`:

1. **Enums, clamping & settings persistence**
   - Round-trip `CollageFormat`, `CollageJpegSubsampling`, and JXL speed/effort
     `to_string ()` / `from_string ()` including unknown-value fallbacks.
   - Verify out-of-range persisted values (`png_compression = 99`,
     `jxl_distance = -5`, `jxl_effort = 42`, etc.) clamp safely on load.
   - Verify `AppSettings` persists all collage format/quality keys across reload
     and resets them cleanly in `reset_to_defaults ()`.
   - Verify `ConversionRuntimeOptions` snapshots and copies `collage_settings`
     independently of later `AppSettings` edits.
2. **Output path & FFmpeg argv**
   - Verify `build_collage_output_path ()` outputs `-collage.png`,
     `-collage.jpg`, and `-collage.jxl` (including special characters and
     collision auto-renaming).
   - Verify `build_collage_argv ()` emits:
     - PNG: `-c:v png -compression_level <N>`
     - JPEG: `-c:v mjpeg -pix_fmt <yuv420p|yuv422p|yuv444p> -color_range pc -q:v <Q>`
     - JXL lossless: `-c:v libjxl -distance 0 -effort <E>`
     - JXL lossy: `-c:v libjxl -distance <D> -effort <E>` (dot decimal even under
       comma locales)
     while preserving `-update 1` and exact `xstack` offsets for all sizes.
3. **Runtime `libjxl` capability check**
   - Unit-test encoder parser against sample `ffmpeg -encoders` output with and
     without `libjxl` (ensuring `libjxl_anim` alone does not match `libjxl`).
   - Verify JXL reports an actionable error when pointed at an FFmpeg stub
     without `libjxl`, and that post-encode collage failure does not fail the
     primary video encode.
4. **Widgets & live FFmpeg/FFprobe integration**
   - GTK widget test in `SettingsDialog`: switching between `PNG`, `JPEG`, and
     `JXL` toggles the exact format-specific quality rows; toggling JXL
     `Lossless` disables/enables the JXL `Compression` control; sidecar filename
     subtitle updates extension.
   - GTK widget test in `CollageWindow`: changing `collage_format` updates both
     the description text and the previewed output path extension.
   - Real FFmpeg + FFprobe test on a small synthetic clip:
     - PNG at compression `0` vs `9` (both valid `png`, level 9 smaller)
     - JPEG at `4:2:0`, `4:2:2`, `4:4:4` (probed `yuvj420p`, `yuvj422p`,
       `yuvj444p`) and high vs low quality (different file sizes)
     - JXL lossless (`-distance 0`) and lossy (`-distance 1.0` vs `10.0`,
       skipping cleanly via `Test.skip` if local FFmpeg lacks `libjxl`)
   - Bulk-conversion test confirming staged `.jpg` / `.jxl` sidecars publish
     with the matching extension next to the converted video.
