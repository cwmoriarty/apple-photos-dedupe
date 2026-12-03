# ApplePhotosDedupe

Native macOS Swift application that finds exact and visually similar photos, Live Photos, and videos inside Apple Photos (and local folders), ranks the best copy to keep, and stages duplicate candidates into a **"Review Duplicates"** album in Apple Photos.

## Highlights

- **Multi-tier detection** (adapted from Czkawka, digiKam, dupeGuru, jdupes, imagededup, difPy, and VDF):
  - **Tier 1 (Exact)**: Resource byte size -> `SHA-256` / `CryptoKit` digest over `PHAssetResource` streams.
  - **Tier 2 (Perceptual Images)**: EXIF orientation normalization + corrupt-decode guard + selectable `pHash` (2D-DCT via Accelerate `vDSP`), `dHash` (gradient), `wHash` (Haar wavelet), and Apple `Vision` (`VNGenerateImageFeaturePrintRequest` cosine distance), with 90°/180°/270° rotation matching.
  - **Tier 3 (Videos & Live Photos)**: Duration pre-filter -> `VideoToolbox` keyframe sampling -> temporal DCT / multi-frame `pHash` + optional audio sub-clip alignment.
- **Non-destructive Apple Photos staging**:
  - Deterministic Keep-Rule ranking picks one keeper per group (Favorites lock, RAW+JPEG awareness, highest resolution/bitrate, EXIF completeness, earliest `creationDate`) and adds only the redundant candidates to the **"Review Duplicates"** album (`PHAssetCollectionChangeRequest`) so you can review or delete them safely inside Apple Photos.
- **Persistent SQLite WAL cache**: Indexes `PHAsset.localIdentifier` + `modificationDate` so repeat scans only hash new or edited assets.

## Build & Run (No Xcode Required)

```bash
swift test
swift build
SIGNING_MODE=adhoc ./Scripts/package_app.sh debug
open ./ApplePhotosDedupe.app
```

## Release & TestFlight

```bash
# Universal Developer ID signed & notarized DMG + ZIP in dist/
./Scripts/sign-and-notarize.sh

# Universal Mac App Store signed .pkg uploaded to TestFlight
./Scripts/upload_testflight.sh
```

See [SPEC.md](SPEC.md) for the full architecture and algorithm pipeline.
