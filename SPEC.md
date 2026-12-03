# ApplePhotosDedupe — Architecture & Specification

## 1. Purpose

Apple Photos' built-in Duplicates album uses fixed thresholds, gives no control over perceptual algorithms, misses rotated or cropped exports, and offers no customizable Keep-Rule ranking. **ApplePhotosDedupe** is a native Swift + SwiftUI macOS app (`macOS 15+`, Swift 6) that brings the multi-modal deduplication and deterministic Keep-Rule architecture from **SynDirStat** natively to PhotoKit.

Instead of deleting assets directly without visual confirmation, ApplePhotosDedupe stages non-keeper duplicate candidates into a dedicated **"Review Duplicates"** album inside Apple Photos (and supports optional `PHAssetChangeRequest.deleteAssets` triggering macOS's native confirmation sheet).

---

## 2. Design & Ecosystem Standards

- **Packaging**: Pure SwiftPM layout (`Package.swift` + `Scripts/package_app.sh` producing `ApplePhotosDedupe.app` with PhotoKit `Info.plist` usage descriptions).
- **Accent Palette (`milkweed.app` green)**:
  - Light mode: accent `#2d6a4f`, hover `#23533d`, soft tint `rgba(45, 106, 79, 0.11)`, on-accent ink `#ffffff`.
  - Dark mode: accent `#74c69d`, hover `#8fd4b2`, soft tint `rgba(116, 198, 157, 0.14)`, on-accent ink `#0c1f17`.
- **Plain Copy**: Short, clear UI labels without filler or buzzwords.

---

## 3. Detection Tiers & Algorithms

### Tier 1: Exact Asset Resources (`jdupes` / `fclones` style)
- Group `PHAsset` items by primary `PHAssetResource` byte size (`unsignedLongLongValue` via KVC/resource metadata).
- Stream 4 KB head + 4 KB tail digest, followed by full `SHA-256` (`CryptoKit`) on size/partial collisions via `PHAssetResourceManager.requestData`.

### Tier 2: Perceptual Image Similarity & Defect Guard (`Czkawka`, `digiKam`, `imagededup`, `difPy`)
- Request normalized `CGImage` thumbnails (`512x512` `PHImageRequestOptions` with `.highQualityFormat`, local-only vs iCloud download toggle) and flag decode/truncation failures so corrupt assets are never elected keeper.
- Selectable modes:
  1. **`pHash` (`64`-bit or `256`-bit 2D-DCT)** via `Accelerate` (`vDSP`) — default general-purpose matcher across JPEG/HEIC recompression and resizes.
  2. **`dHash` (Gradient)** — fast horizontal/vertical luminance gradient hash.
  3. **`wHash` (Haar Wavelet)** — multiresolution 2D Haar wavelet signature (`digiKam` style).
  4. **`Vision FeaturePrint`** — `VNGenerateImageFeaturePrintRequest` (`VNFeaturePrintObservation.computeDistance`) for semantic/cropped/rotated variants.
- Optional dihedral 90°/180°/270° rotation invariance and BK-Tree / bit-sliced Hamming lookup so similarity slider changes (`85%..100%`) re-cluster cached hashes instantaneously.

### Tier 3: Video & Live Photo Similarity (`VDF` / `Czkawka`)
- Duration tolerance pre-filter (`PHAsset.duration`).
- `AVAssetImageGenerator` (`VideoToolbox` hardware decode) keyframe sampling with `cutEnds` intro/outro trimming -> multi-frame `pHash` / 3D-DCT temporal signature.

---

## 4. Deterministic Keep-Rule Engine & Safety Invariants

Within every duplicate group, assets are ranked by a deterministic tuple (`KeepPolicy`):
1. **Protected Locks**: `asset.isFavorite == true` or membership in user-designated Protected Albums (`lockedKeeper = true`).
2. **Decode Health & Format Fidelity**: Intact decode; RAW / RAW+JPEG / ProRAW / lossless PNG > HEIC > JPEG; Live Photo paired video preserved over flattened still.
3. **Resolution & Bitrate**: `pixelWidth * pixelHeight`, then resource byte size.
4. **Metadata Completeness & Timestamp**: Presence of GPS `location` and EXIF `creationDate`, ordered by `oldest` (default) or `newest`.

**Hard Safety Invariant**: At least **one** valid, uncorrupted asset in every duplicate group MUST remain unselected as the keeper.

---

## 5. Apple Photos `"Review Duplicates"` Album Workflow

- `PhotoAlbumStager` looks up a top-level user album titled `"Review Duplicates"` (or creates it via `PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "Review Duplicates")`).
- Executing **Stage to "Review Duplicates"** adds only the non-keeper duplicate candidates (excluding any asset already present in that album) in batched `PHPhotoLibrary.shared().performChanges` transactions.
- Side-by-side Loupe UI lets the user inspect keeper vs. candidate with synchronized zoom, resolution/format/EXIF badges, and one-click keeper swap before staging.
