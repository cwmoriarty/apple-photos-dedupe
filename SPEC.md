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
- **Local Folders**: Groups regular files (skipping symlinks and out-of-tree targets) by exact byte count, computes `4 KB` head and `4 KB` tail `SHA-256` slices on size collisions, and streams full `64 KB`-chunked `CryptoKit.SHA256` only when partial digests collide.
- **Apple Photos**: Runs bounded parallel PhotoKit thumbnail analysis first, clusters via Pigeonhole Multi-Index Hashing, returns groups immediately, and streams public `PHAssetResourceManager.requestData` lazily on inspected groups to compute exact byte counts and `SHA-256` digests without private KVC calls.

### Tier 2: Perceptual Image Similarity and Decode Guard
- Decodes EXIF-oriented thumbnails via embedded EXIF fast-path (`kCGImageSourceCreateThumbnailFromImageIfAbsent` >= `48 px`, fallback `128 px` / `512 px` for Vision) or `PHCachingImageManager` `.fastFormat` (`96 px` thumbnail strip) with deferred `PHAssetResource` metadata hydration and full-image readability verification strictly on matched duplicate groups.
- Zero-allocation `19.4 KB` stack-slab hashing with in-place Hoare quickselect median and inline `SIMD4<UInt64>` signature storage across:
  1. **`pHash` (`64`-bit 2D-DCT)** via truncated `Accelerate` (`vDSP`) matrix multiplies over `64` pure AC coefficients (excluding DC `[0,0]` for uniform brightness invariance, with quantized luminance fallback for featureless solid-color frames).
  2. **`dHash` (Gradient)** — `64`-bit horizontal luminance gradient hash using precomputed uniform fractional box weights.
  3. **`wHash` (Haar Wavelet)** — `64`-bit fused two-level 2D Haar wavelet signature.
  4. **`Apple Vision`** — four-orientation (`0°`, `90°`, `180°`, `270°`) L2-normalized `VNGenerateImageFeaturePrintRequest` cosine similarity via `vDSP_dotpr`, backfilled on demand and indexed with a static precomputed `72 × 64` Rademacher LSH table.
- Symmetric dihedral `90°/180°/270°` rotation matching and exact Pigeonhole Multi-Index Hashing (parallel CSR table construction, Norouzi-Punjani-Fleet exact table pruning, `36 KB` L1-resident open-addressed neighbor dedup, sparse adjacency) paired with star-pivot medoid partitioning and cancellable off-main-thread slider re-clustering (`85%..100%`).
- Zero-copy little-endian `APD1` binary signature decoding inside SQLite WAL (`HashCacheStore`, with transparent legacy JSON read fallback and stale-column invalidation on `mod_timestamp` change).

### Tier 3: Video and Live Photo Similarity
- Parallel duration-sorted sliding-window pre-filter (`max(1.5s, 8% of clip duration)` in `O(V log V + K)`) over unboxed register signatures with star-pivot medoid partitioning.
- `AVAssetImageGenerator` (`VideoToolbox` hardware decode) keyframe sampling at `15%`, `50%`, and `85%` of clip duration with whole-clip four-orientation `64`-bit `pHash` comparison.

---

## 4. Deterministic Keep-Rule Engine and Safety Invariants

Within every duplicate group, assets are ranked by a deterministic tuple (`KeepPolicy`):
1. **Decode Health**: Intact, readable media always ranks ahead of corrupt files; corrupt items can never be elected keeper.
2. **Protected Locks**: `asset.isFavorite == true` (when *Never stage Favorites* is enabled) or membership in user-designated Protected Albums.
3. **Format Fidelity and Live Photo Pairing**: `RAW / ProRAW > PNG / TIFF > HEIC / AVIF > JPEG / WebP`, and paired Live Photos ahead of flattened stills.
4. **Resolution and Bitrate**: `pixelWidth * pixelHeight`, followed by byte size.
5. **Metadata Completeness and Timestamp**: Presence of GPS `location` and capture `creationDate`, ordered by `oldest` (default) or `newest`.

**Hard Safety Invariant**: At least **one** valid, uncorrupted asset in every duplicate group always remains unselected as the keeper. Users can also skip individual candidates in `3+` item groups to keep multiple shots.

---

## 5. Apple Photos `"Review Duplicates"` Album Workflow

- `PhotoAlbumStager` finds or creates a top-level user album titled `"Review Duplicates"`.
- Executing **Stage to "Review Duplicates"** adds only unstaged, non-excluded, non-keeper duplicate candidates (deduplicated against existing album members) in `500`-item `PHPhotoLibrary.shared().performChanges` batches.
- Vintage archival contact-sheet workspace with live group filters (`All`, `Exact`, `Visual`, `Video`, `Unstaged`), throughput telemetry, and self-contained offline **HTML Contact-Sheet**, **JSON**, and **CSV** audit exports.
- 4-mode Optical Loupe (`Side-by-Side`, draggable `Split Wipe` curtain, `Blink` comparator via `B`, and `4×` amplified pixel `Diff Map` via `D`) with `1.0x..6.0x` synchronized zoom/pan, candidate stepping, explicit Keep-Rule decision reasons, and one-click keeper swap.
