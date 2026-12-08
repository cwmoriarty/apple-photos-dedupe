# PhotosDedupe

PhotosDedupe is a native macOS app (`macOS 15+`) that finds exact and near-duplicate photos, Live Photos, and videos inside Apple Photos or local folders. It keeps the highest-fidelity copy in each group and adds redundant copies to a **Review Duplicates** album in Apple Photos so nothing is deleted automatically.

- **Website**: https://cwmoriarty.com/apple-photos-dedupe/
- **Privacy Policy**: https://cwmoriarty.com/apple-photos-dedupe/privacy.html
- **Latest Release**: https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest

## Quick Start for Mac Users

Install with Homebrew:

```bash
brew install --cask cwmoriarty/tap/photos-dedupe
```

> [!NOTE]
> If Homebrew asks to trust the tap on first install, run `brew trust cwmoriarty/tap` once and re-run the install command.

Or install manually from the disk image:

1. Download **`PhotosDedupe-1.0.1.dmg`** from [Releases](https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest) and drag **PhotosDedupe** into **Applications**.
2. Open **PhotosDedupe**, click **Scan Apple Photos**, and allow Photos access when macOS asks.
3. Inspect duplicate groups side by side (adjusting the **Similarity** slider, clicking **Skip** on any photo you want to keep too, or opening **Loupe Compare**), then click **Stage to Album**.
4. Open **Apple Photos**, inspect the **Review Duplicates** album, and delete staged copies whenever you are ready.

To scan a folder on disk instead of Apple Photos, switch **Source** in the left sidebar to **Local Folder**, choose a folder, and click **Scan Folder**. Non-keeper duplicates in local folders move to macOS Trash only after you confirm, and symbolic links pointing outside the chosen folder are ignored.

## Why PhotosDedupe Beats Apple Photos' Built-In Duplicates

Apple Photos includes a basic *Duplicates* album, yet it operates on an opaque background schedule with fixed internal rules. PhotosDedupe gives you direct control over every stage of detection, inspection, and keeper selection:

| Capability | Apple Photos Built-In Duplicates | PhotosDedupe |
| :--- | :--- | :--- |
| **When scans run** | Background-only indexing while idle; no manual start button | Immediate on-demand multi-core scan with live progress |
| **Supported sources** | System Photos library only | Apple Photos library and any local folder on disk |
| **Algorithms and threshold** | Fixed internal cutoff; misses many chat re-saves and resizes | Four selectable algorithms (`pHash`, `dHash`, `wHash`, `Apple Vision`) with a live `85%` to `100%` similarity slider |
| **Rotated copies** | Frequently misses `90°`, `180°`, or `270°` saves when EXIF orientation tags are stripped | Symmetric four-orientation (`0°`, `90°`, `180°`, `270°`) matching across all image modes, Apple Vision, and videos |
| **Burst-shot safety** | Can group similar consecutive shots without clear similarity visibility | Star-pivot clustering requires every item to meet the threshold directly against the group anchor, preventing burst chains |
| **Corrupt file protection** | Can merge onto a truncated or damaged file if its metadata looks newer | Verifies primary image decode health first; corrupt files are flagged and can never be chosen as keeper |
| **Keeper selection rules** | Hidden *Merge* heuristic with no protected albums | Explicit priority (`Favorites / Protected Albums -> RAW > PNG/TIFF > HEIC > JPEG/WebP -> Live Photo -> resolution -> byte size -> GPS and date`) |
| **Partial group control** | All-or-nothing merge per row | One-click **Set as Keeper** swap plus per-photo **Skip** to keep multiple shots in a `3+` item group |
| **Visual verification** | Small thumbnails without synchronized zoom | Side-by-Side Loupe with `1x` to `4x` synchronized slider and trackpad pinch zoom, pan, and candidate stepping |
| **Deletion safety** | *Merge* moves non-keepers straight to *Recently Deleted* in one step | Stages non-keepers into a standard **Review Duplicates** album so nothing is removed until you delete it yourself |
| **iCloud bandwidth control** | Managed automatically by `photolibraryd` | **Allow iCloud downloads** is off by default so *Optimize Mac Storage* libraries stay in iCloud unless you opt in |

## How the Detection Algorithm Works

PhotosDedupe runs a three-tier local pipeline across a bounded worker pool (`up to 8` CPU cores), backed by a persistent SQLite WAL cache so repeat scans only hash new or modified items.

### Tier 1: Byte-Exact `SHA-256` Verification

- **Local Folders**: Regular files (excluding symbolic links) are grouped by exact byte count first. Only files with colliding byte sizes read `4 KB` head and `4 KB` tail slices, and full `64 KB`-chunked `CryptoKit` `SHA-256` streaming runs only when both byte size and head/tail slices collide.
- **Apple Photos**: After perceptual clustering narrows the library down to candidate duplicate groups, `PHAssetResourceManager` streams primary asset bytes on those candidates to compute exact byte sizes and confirm byte-identical `SHA-256` matches using public PhotoKit APIs.

### Tier 2: Perceptual Image Hashing and Apple Vision

Each readable photo is decoded to an EXIF-oriented `512 × 512` bitmap via `ImageIO` (`kCGImageSourceCreateThumbnailFromImageAlways`) or PhotoKit (`.highQualityFormat`). A `32 × 32` grayscale luminance grid is rasterized and rotated into all four dihedral orientations (`0°`, `90°`, `180°`, `270°`) so sideways exports match without re-decoding disk files.

You can switch between four matchers at any time:

1. **`pHash` (`64`-bit 2D-DCT via Accelerate `vDSP`)**: Computes a `32 × 32` Type-II 2D Discrete Cosine Transform using `vDSP_mmul` matrix multiplication and extracts `64` low-frequency AC coefficients (excluding the `[0, 0]` DC average brightness term). Bits are quantized against the AC median, making the hash invariant to uniform exposure shifts, HEIC-to-JPEG recompression, and downscaling.
2. **`dHash` (`64`-bit Luminance Gradient)**: Integrates the `32 × 32` grid onto `9 × 8` equal-area fractional cells and compares adjacent horizontal intensities with a `0.25`-level deadzone to suppress floating-point rounding noise across flat skies and backgrounds.
3. **`wHash` (`64`-bit 2D Haar Wavelet)**: Applies two levels of 2D Haar wavelet decomposition (`32 × 32 -> 16 × 16 -> 8 × 8` `LL` approximation subband) and quantizes the `64` subband coefficients against their median to capture multi-scale layout and local contrast.
4. **`Apple Vision` (`VNGenerateImageFeaturePrintRequest`)**: Extracts four-orientation (`0°`, `90°`, `180°`, `270°`) neural feature print vectors on Apple Silicon / Neural Engine, L2-normalizes each float vector once, and computes cosine similarity via `vDSP_dotpr`. Catches cropped, bordered, or aspect-trimmed saves that shift pixel grids; if you start with a fast `pHash` scan and switch to `Apple Vision`, missing feature prints backfill automatically.

### Metric BK-Tree Lookup and Star-Pivot Burst Protection

- **Instant threshold changes**: `64`-bit hashes are indexed in a metric BK-tree using Hamming distance bounds (`triangle inequality` pruning), running off the main thread so dragging the similarity slider (`85%` to `100%`) re-clusters thousands of cached signatures without freezing the UI or re-reading photos.
- **No transitive burst chaining**: Plain single-linkage (`Union-Find`) clustering can chain a `15`-photo burst or pan (`A ~ B`, `B ~ C`, ..., `N ~ O`) into a single group even when `A` and `O` look nothing alike. PhotosDedupe partitions connected components using **star-pivot medoid selection**: the highest-degree anchor is chosen first, and only items whose direct similarity to that anchor meets your threshold join the group.

### Tier 3: Hardware Video Keyframes and Live Photos

- **Duration pre-filter**: Video pairs whose durations differ by more than `max(1.5s, 8% of clip duration)` are skipped immediately before frame comparison.
- **Keyframe sequence hashing**: `AVAssetImageGenerator` (`VideoToolbox` hardware decode) samples orientation-normalized frames at `15%`, `50%`, and `85%` of clip duration (avoiding `0.0s` black fade-in frames) and compares whole-clip four-orientation `64`-bit `pHash` sequences across resolutions and codecs (`.mov`, `.mp4`, `.m4v`).
- **Live Photo preservation**: Paired Live Photos (`photoLive` / `.pairedVideo`) outrank flattened still exports of the same shot.

### Incremental SQLite WAL Cache

- Signatures, pixel dimensions, video durations, and `SHA-256` digests are stored in a local SQLite WAL database (`hash_cache_v1.sqlite`) using reused prepared statements and batched `BEGIN IMMEDIATE` transactions.
- Entries invalidate automatically whenever an item's `modificationDate` or byte count changes.
- Corrupt files and skipped iCloud-only assets are never written to the cache, so turning on **Allow iCloud downloads** later cleanly scans previously skipped cloud items.

## How Keep Rules Work

At least one intact, readable file in every duplicate group always stays untouched as the **Keeper**. Ties break in this fixed order:

1. **Decode health**: Corrupt or unreadable files are flagged and never chosen as keeper.
2. **Protected locks**: Favorites and photos inside any user-selected **Protected Albums** stay locked and are never staged.
3. **Format fidelity and Live Photos**: Lossless and camera originals win first (`RAW > PNG/TIFF > HEIC > JPEG/WebP`), and paired Live Photos win over flattened stills.
4. **Resolution and file size**: Higher pixel count (`width × height`) wins next, followed by larger byte size.
5. **Metadata and capture date**: Presence of GPS coordinates, then original capture timestamp (`Oldest` by default, or `Newest`).

You can override the chosen keeper in any group with one click (**Set as Keeper**) or click **Skip** on individual candidates to keep multiple copies.

## Privacy and Security

- Runs inside the **macOS App Sandbox** with zero network client or server entitlements, zero telemetry, and zero third-party dependencies.
- **Allow iCloud downloads** is off by default so Macs using *Optimize Mac Storage* skip iCloud-only items without downloading originals. If you turn it on, macOS PhotoKit (`photolibraryd`) may fetch your own iCloud Photos originals from Apple during a scan.
- Hashes are cached locally in `~/Library/Containers/com.cwmoriarty.apple-photos-dedupe/Data/Library/Application Support/PhotosDedupe/hash_cache_v1.sqlite` (SQLite WAL mode) so repeat scans only process new or edited items.

See [SPEC.md](SPEC.md) for architecture details.

## License

MIT License. See [LICENSE](LICENSE).
