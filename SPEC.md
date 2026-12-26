# apple-photos-dedupe — Architecture and Specification

## 1. Purpose

`apple-photos-dedupe` is a native Swift and SwiftUI macOS app (`macOS 15+`, Swift 6) for exact and perceptual deduplication of Apple Photos libraries and local folders using deterministic Keep-Rule ranking.

Instead of deleting assets automatically, `apple-photos-dedupe` stages non-keeper duplicate candidates into a dedicated **"Review Duplicates"** album inside Apple Photos (or moves confirmed local-folder duplicates to macOS Trash).

---

## 2. Design and Ecosystem Standards

- **Packaging**: Pure SwiftPM layout (`Package.swift` + `Scripts/package_app.sh` producing `apple-photos-dedupe.app` with PhotoKit `Info.plist` usage descriptions and `PrivacyInfo.xcprivacy`).
- **Accent Palette (`milkweed.app` green)**:
  - Light mode: accent `#2d6a4f`, hover `#23533d`, soft tint `rgba(45, 106, 79, 0.11)`, on-accent ink `#ffffff`.
  - Dark mode: accent `#74c69d`, hover `#8fd4b2`, soft tint `rgba(116, 198, 157, 0.14)`, on-accent ink `#0c1f17`.
- **Plain Copy**: Short, direct UI labels without filler or buzzwords.

---

## 3. Detection Tiers and Algorithms

### Tier 1: Byte-Exact Verification
- **Local Folders**: Groups regular files (skipping symlinks and out-of-tree targets) by exact byte count, computes parallel `4 KB` head and `4 KB` tail `SHA-256` slices on size collisions, and streams full `64 KB`-chunked `CryptoKit.SHA256` only when partial digests collide. Moving local duplicates to Trash runs off `@MainActor`.
- **Apple Photos**: Runs bounded parallel PhotoKit thumbnail analysis first, clusters via Pigeonhole Multi-Index Hashing, returns groups immediately, and streams public `PHAssetResourceManager.requestData` asynchronously in the background (plus on-demand when selecting a group) to populate exact byte counts and `SHA-256` digests without private KVC calls.

### Tier 2: Perceptual Image Similarity and Decode Guard
- Decodes EXIF-oriented thumbnails via embedded EXIF fast-path (`kCGImageSourceCreateThumbnailFromImageIfAbsent` >= `48 px`, fallback `128 px` / `512 px` for Vision) or rolling-window `PHCachingImageManager` `.fastFormat` (`96 px` thumbnail strips with automatic window eviction) with deferred `PHAssetResource` metadata hydration (including RAW+JPEG pair recognition and automatic re-hydration on live slider changes) and full-image readability verification strictly on matched duplicate groups.
- Zero-allocation `19.4 KB` stack-slab hashing with in-place Hoare quickselect median and inline `SIMD4<UInt64>` signature storage across:
  1. **`pHash` (`64`-bit 2D-DCT)** via truncated `Accelerate` (`vDSP`) matrix multiplies over `64` pure AC coefficients (excluding DC `[0,0]` for uniform brightness invariance, with quantized luminance fallback for featureless solid-color frames).
  2. **`dHash` (Gradient)** — `64`-bit horizontal luminance gradient hash using precomputed uniform fractional box weights.
  3. **`wHash` (Haar Wavelet)** — `64`-bit fused two-level 2D Haar wavelet signature.
  4. **`Apple Vision`** — four-orientation (`0°`, `90°`, `180°`, `270°`) L2-normalized `VNGenerateImageFeaturePrintRequest` cosine similarity via `vDSP_dotpr`, backfilled on demand (with explicit user confirmation above `1,000` uncached items) and indexed with a static precomputed `72 × 64` Rademacher LSH table.
- Symmetric dihedral `90°/180°/270°` rotation matching and exact Pigeonhole Multi-Index Hashing (pure-POD flat linked-list unique nodes, parallel CSR table construction, Norouzi-Punjani-Fleet exact table pruning, `36 KB` L1-resident open-addressed neighbor dedup, sparse adjacency) paired with star-pivot medoid partitioning and cancellable off-main-thread slider re-clustering (`85%..100%`).
- Zero-copy little-endian `APD1` binary signature decoding inside SQLite WAL (`HashCacheStore`, with transparent legacy JSON read fallback, stale-column invalidation on `mod_timestamp` or `byte_size` change, automatic orphaned Photos row pruning under Full Access, and user-initiated cache clearing with size stats).

### Tier 3: Video and Live Photo Similarity
- Parallel duration-sorted sliding-window pre-filter (`max(1.5s, 8% of clip duration)` in `O(V log V + K)`) over unboxed register signatures with star-pivot medoid partitioning.
- `AVAssetImageGenerator` (`VideoToolbox` hardware decode at `128 px` with proportional IDR keyframe tolerances `min(0.5s, 8%T)`) sampling at `15%`, `50%`, and `85%` of clip duration with whole-clip four-orientation `64`-bit `pHash` comparison.

---

## 4. Deterministic Keep-Rule Engine and Safety Invariants

Within every duplicate group, assets are ranked by a deterministic strict total order (`KeepPolicy`):
1. **Decode Health**: Intact, readable media always ranks ahead of corrupt files; corrupt items can never be elected keeper.
2. **Protected Locks**: `asset.isFavorite == true` (when *Protect Favorites* is enabled) or membership in user-designated Protected Albums.
3. **Coarse Resolution Tier**: Full camera resolution (`>= 6 MP`) > HD (`>= 1.5 MP`) > small web/share (`>= 0.35 MP`) > tiny thumbnails (`< 0.35 MP`), preventing tiny lossless PNG thumbnails from displacing full-resolution camera originals.
4. **Format Fidelity and Live Photo Pairing**: Within the same resolution tier, `RAW / ProRAW / RAW+JPEG > PNG / TIFF > HEIC / AVIF > JPEG / WebP`, and paired Live Photos ahead of flattened stills.
5. **Fine Resolution and Bitrate**: Exact `pixelWidth * pixelHeight`, followed by byte size.
6. **Metadata Completeness and Timestamp**: Presence of GPS `location` and capture `creationDate`, ordered by `oldest` (default) or `newest`, tie-broken deterministically by asset ID.

**Hard Safety Invariant**: At least **one** valid, uncorrupted asset in every duplicate group always remains unselected as the keeper. Users can also skip individual candidates in `3+` item groups to keep multiple shots.

---

## 5. Apple Photos `"Review Duplicates"` Album Workflow

- `PhotoAlbumStager` finds or creates a top-level user album titled `"Review Duplicates"`, adds unstaged candidates in `500`-item batches without duplicates, and supports 1-click **Undo** (`unstageCandidates`).
- Live `PHPhotoLibraryChangeObserver` automatically prunes externally deleted items from contact sheets when users delete staged items inside Apple Photos (`⌘⌫`).
- Vintage archival contact-sheet workspace with live group filters (`All`, `Exact`, `Visual`, `Video`, `Unstaged`), inline filename search, drag-and-drop folder scanning, live scan rate/ETA telemetry, Limited Photos Access detection, anonymous diagnostic summary copy, and self-contained offline **HTML Contact-Sheet** (with strict offline CSP, embedded JPEG proofs, storage breakdown bar, and interactive Split-Wipe/Blink lightbox), **JSON**, and **CSV** (with `decision_reason`) audit exports.
- 4-mode Optical Loupe (`Side-by-Side`, draggable `Split Wipe` curtain with zoomed panning, `Blink` comparator via `B`, and `4×` amplified pixel `Diff Map` via `D`) with `1×/2×/4×` zoom presets, `+`/`-`/`0` keyboard zoom, live Laplacian focus-sharpness scoring, 3-keyframe video strips, inline side-by-side `AVPlayer` video playback (`P`), explicit Keep-Rule decision reasons, and one-click keeper swap.
