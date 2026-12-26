# apple-photos-dedupe

apple-photos-dedupe is a native macOS app (`macOS 15+`) that finds exact and near-exact duplicate photos, Live Photos, and videos inside Apple Photos or local folders. It keeps the highest-fidelity copy in each group and adds redundant copies to a **Review Duplicates** album.

- **Website**: https://cwmoriarty.com/apple-photos-dedupe/
- **Privacy Policy**: https://cwmoriarty.com/apple-photos-dedupe/privacy.html
- **Latest Release**: https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest

## Quick Start for Mac Users

Install with Homebrew:

```bash
brew install --cask cwmoriarty/tap/apple-photos-dedupe
```

> [!NOTE]
> If Homebrew asks to trust the tap on first install, run `brew trust cwmoriarty/tap` once and re-run the install command.

Or install manually from the disk image:

1. Download **`apple-photos-dedupe-1.3.0.dmg`** from [Releases](https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest) and drag **apple-photos-dedupe** into **Applications**.
2. Open **apple-photos-dedupe**, click **Scan Apple Photos**, and allow **Full Access** when macOS asks (or drag any local folder directly onto the window to scan files on disk).
3. Inspect archival contact sheets side by side (filtering by **All / Exact / Visual / Video / Unstaged**, searching by filename, adjusting the **Similarity** slider, pressing `Space` or `⌘Y` for the 4-mode **Optical Loupe** with **Side-by-Side**, **Split Wipe**, **Blink (`B`)**, **4× Pixel Diff (`D`)**, live **Focus Sharpness** comparison, **3-Keyframe Video Filmstrips**, and inline **Play Video (`P`)**, `K` or `⌘K` to **Skip**, `S` or `⌘↩` to **Stage**, `[` / `]` to step sheets, or `⌥⌘E` / `⌘E` / `⇧⌘E` to export an offline interactive **HTML Contact Sheet** with built-in Split-Wipe lightbox, JSON, or CSV audit report), then click **Stage to Album** (with 1-click **Undo** in the status banner).
4. Open **Apple Photos**, inspect the **Review Duplicates** album, select the staged copies, and press **`⌘⌫` (Command-Delete)** to move them to **Recently Deleted** (pressing plain `Delete` inside a Photos album only removes them from the album; deleted items sync out of open contact sheets automatically). You can also reset the local hash database anytime from **File > Clear Local Hash Cache…**.

To scan a folder on disk instead of Apple Photos, switch **Source** in the left sidebar to **Local Folder**, choose a folder, and click **Scan Folder**. Non-keeper duplicates in local folders move to macOS Trash only after you confirm, and symbolic links pointing outside the chosen folder are ignored.

## How the Algorithm Works

The engine processes $N$ media items through three progressive tiers—exact cryptographic digests, `64`-bit / vector perceptual similarity, and temporal video keyframe matching—followed by graph partitioning and deterministic tuple ranking.

### 1. Tier 1: Stratified Exact Hashing (`ExactHasher`)

Cryptographic hashing (`SHA-256`) has zero false positives in practice, yet reading every byte of $N$ large media files costs $O\!\left(\sum_{i=1}^N B_i\right)$ disk I/O, and any single re-saved EXIF tag or recompression changes the digest completely.

To minimize disk reads on local folders, Tier 1 applies a three-stage filter:

1. **Size bucketing ($O(N)$ metadata)**: Group files by exact byte length $B_i$. Any file in a singleton bucket ($|\text{bucket}| = 1$) cannot have a byte-identical duplicate and skips Tier 1 I/O entirely.
2. **Boundary slice digest ($O(1)$ I/O per collision)**: For buckets with $\ge 2$ files, seek and hash `[file_length || first 4 KB || last 4 KB]`. Distinct photos or videos that happen to share the same byte count almost always diverge in container headers or trailing blocks.
3. **Constant-memory streaming `SHA-256` ($O(B_i)$ I/O, $O(1)$ RAM)**: Only files colliding on both byte count and boundary digest stream through `CryptoKit.SHA256` in `64 KB` buffers. In Apple Photos mode (where PhotoKit has no random-access `seek` API), primary `PHAssetResource` streams run only on candidate clusters already narrowed down by Tier 2/3 perceptual matching.

### 2. Tier 2: Perceptual Image Hashing and Embeddings (`PerceptualHasher`)

To catch duplicates across lossy codecs (`RAW` $\to$ `HEIC` $\to$ `JPEG`), downscaling, brightness shifts, and `90°` rotations, Tier 2 maps pixel content into a compact metric space where visually similar images have small distance.

#### Preprocessing and $C_4$ Dihedral Grids

Each file is decoded via `ImageIO` (reading embedded EXIF thumbnails via `kCGImageSourceCreateThumbnailFromImageIfAbsent` when `>= 48 px`, falling back to `kCGImageSourceCreateThumbnailFromImageAlways` at `128 px` for spatial hashes or `512 px` for `Apple Vision`) or PhotoKit's `PHCachingImageManager` (prefetching `96 × 96` `.fastFormat` memory-mapped thumbnail strips for spatial hashes and deferring `PHAssetResource` XPC metadata round-trips strictly to matched duplicate clusters). The image is resampled onto a `32 × 32` grayscale luminance matrix $G^{(0)} \in \mathbb{R}^{32 \times 32}$ inside a single `19.4 KB` stack-allocated scratch slab (zero heap array allocations per photo), and the three `90°` rotations $G^{(90)}, G^{(180)}, G^{(270)}$ are generated in place before packing all three encoders into inline `SIMD4<UInt64>` registers:

$$G^{(90)}_{c, \, 31 - r} = G^{(0)}_{r, c}, \qquad G^{(180)}_{31 - r, \, 31 - c} = G^{(0)}_{r, c}, \qquad G^{(270)}_{31 - c, \, r} = G^{(0)}_{r, c}$$

#### Four Selectable Encoders

1. **`pHash` (`64`-bit 2D Type-II Discrete Cosine Transform)**:
   Computes the low-frequency `8 × 9` subblock of the separable 2D-DCT on $G \in \mathbb{R}^{32 \times 32}$ via two truncated `Accelerate` `vDSP_mmul` matrix multiplications (`(8 × 32) × (32 × 32) × (32 × 9)`, `6.2×` fewer FLOPs than a full `32 × 32` transform) using a precomputed orthonormal cosine basis $B$:

   $$C = B_{0:8} \, G \, B_{0:9}^{\mathsf{T}}, \qquad B_{u, x} = \alpha_u \cos\!\left(\frac{\pi (2x + 1) u}{64}\right)$$

   Lossy JPEG/HEIC compression discards high spatial frequencies (large $u, v$) while preserving low frequencies near the top-left `8 × 8` submatrix. Coefficient $C_{0,0}$ (the DC average luminance) is deliberately excluded and replaced by $C_{0,8}$, yielding `64` zero-mean AC coefficients $\{c_0, \dots, c_{63}\}$. Setting bit $k = 1$ iff $c_k > \mathrm{median}(c)$ makes the resulting `UInt64` invariant to any positive affine brightness shift $G' = aG + b$ ($a > 0$), because adding $b$ alters only $C_{0,0}$ and multiplying by $a$ scales all AC terms and their median equally. For featureless solid-color frames (`max - min < 2.0`), all three spatial hashes (`pHash`, `dHash`, `wHash`) emit a deterministic hash of quantized mean luminance so solid black and solid white images never collapse onto `0x0`.

2. **`dHash` (`64`-bit Spatial Luminance Gradient)**:
   Integrates $G$ onto a `9 × 8` grid of equal-area cells (`32/9 × 4` pixels each) using exact fractional pixel-overlap weights, then encodes horizontal derivatives across each row (`8` differences $\times$ `8` rows $= 64$ bits):

   $$\mathrm{bit}_{r, c} = \mathbb{I}\!\left(\bar{I}_{r, c} - \bar{I}_{r, c+1} > 0.25\right)$$

   The `0.25` intensity deadzone prevents `1e-5` IEEE-754 floating-point division rounding errors from generating random `1` bits across flat regions (such as uniform sky).

3. **`wHash` (`64`-bit Two-Level 2D Haar Wavelet)**:
   Applies two separable `2 × 2` Haar low-pass decomposition steps (`32 × 32` $\to$ `16 × 16` $\to$ `8 × 8` $LL$ approximation subband) and quantizes the `64` coefficients against their median. Unlike pure DCT basis functions (which span the entire `32 × 32` domain), Haar wavelets retain spatial locality alongside coarse scale structure.

4. **`Apple Vision` (L2-Normalized Neural Feature Prints)**:
   Runs `VNGenerateImageFeaturePrintRequest` across `.up`, `.right`, `.down`, and `.left` orientations to extract high-dimensional scene embeddings $v \in \mathbb{R}^d$, normalizing each vector to unit Euclidean length $\hat{v} = v / \|v\|_2$ once at index time. Cosine similarity between two embeddings reduces to a single hardware-vectorized inner product (`vDSP_dotpr`):

   $$\cos(\theta) = \frac{u \cdot v}{\|u\|_2 \, \|v\|_2} = \hat{u} \cdot \hat{v}$$

   Because learned convolutional/transformer feature maps pool semantic regions rather than fixed `32 × 32` grid cells, `Apple Vision` tolerates edge cropping and aspect-ratio framing that shift spatial hashes.

#### Symmetric Rotational Distance

For `64`-bit hashes, Hamming distance between two digests $x, y \in \{0,1\}^{64}$ compiles to one `XOR` and one `CNT` / `POPCNT` CPU instruction (`(x ^ y).nonzeroBitCount`). Because lossy compression interacts slightly differently before vs. after discrete rotation, rotational distance is symmetrized across both arguments so $s(A, B) = s(B, A)$ holds identically:

$$d_{\mathrm{sym}}(A, B) = \min\!\left(\min_{r \in C_4} \mathrm{popcount}\!\left(h_A^{(0)} \oplus h_B^{(r)}\right), \; \min_{r \in C_4} \mathrm{popcount}\!\left(h_B^{(0)} \oplus h_A^{(r)}\right)\right)$$

$$s(A, B) = \mathrm{round}\!\left(\frac{64 - d_{\mathrm{sym}}(A, B)}{64} \times 100\right)$$

### 3. Pigeonhole Multi-Index Hashing and Star-Pivot Partitioning (`BKTreeClusterer`)

Once $N$ items are hashed, grouping them at library scale ($N \ge 400{,}000$) presents three algorithmic problems:

1. **Why naive BK-trees degenerate on `64`-bit Hamming spaces**: Distances between random `64`-bit hashes follow $\mathrm{Binomial}(64, 0.5)$ ($\mu = 32, \, \sigma = 4$). At radius $r = 5\text{–}7$ bits, the triangle-inequality band $[32 - r, \, 32 + r]$ covers $80\%\text{–}92\%$ of all branches, collapsing a BK-tree back toward $O(N^2)$ pointer chasing.
2. **Degenerate identical-hash cliques**: Large libraries contain thousands of dark, blank, or identical-hash images; building a naive pairwise adjacency graph over $M = 5{,}000$ identical hashes creates an $O(M^2)$ clique (`25M` edges).
3. **Transitive single-linkage burst chaining**: Standard `Union-Find` connected components chain sequential burst photos $P_0, P_1, \dots, P_k$ into one giant cluster even when $d(P_0, P_k) \gg r$.

#### Exact Pigeonhole Multi-Index Hashing (MIH)

First, items sharing identical canonical hash tuples collapse into a single `UniqueNode`, turning a `5,000`-item identical-hash clique into one $O(1)$ node.

Next, `apple-photos-dedupe` partitions each `64`-bit hash into $m$ disjoint bit blocks ($m = 4$ blocks of `16` bits for $r \le 7$; $m = 5$ blocks of `13/12` bits for $r \in \{8, 9\}$) stored in flat contiguous Compressed Sparse Row (CSR) arrays (`65,536` buckets per `16`-bit table, averaging ~`6` items per bucket at $N = 400{,}000$). By the **Pigeonhole Principle**, if two `64`-bit integers differ in at most $r$ bits, at least one of the $m$ disjoint blocks differs in at most:

$$k = \left\lfloor \frac{r}{m} \right\rfloor \text{ bits}$$

- For $r \le 3$ ($95\%\text{–}100\%$): $k = 0$ (`4` direct array lookups per hash).
- For $4 \le r \le 7$ ($89\%\text{–}94\%$): $k = 1$. After probing all $m$ tables at `0` errors, the **Norouzi–Punjani–Fleet exact substring lemma** bounds the final `1`-error pass to only $q = r - m k + 1$ tables (`1` table at `94%` / $r = 4$ — `75%` fewer Pass-1 probes; `2` tables at `92%` / $r = 5$ — `50%` fewer Pass-1 probes) with zero loss of recall.

Because all $m$ CSR tables are built concurrently across CPU cores, identical hashes collapse into pure-POD nodes backed by a flat linked-list (zero per-node heap allocations), and each parallel query worker uses a `36 KB` L1-resident open-addressed neighbor table plus sparse adjacency limited to matched nodes, `400,000` items cluster in under `0.3` seconds at `92%` with `90°` rotations. For `Apple Vision` libraries larger than `2,500` items, a static precomputed `72 × 64` Rademacher projection table feeds `6` independent `12`-bit LSH band tables with `1`-bit multi-probe before verifying exact `vDSP_dotpr` cosine similarity.

#### Star-Pivot Graph Partitioning vs. Single-Linkage `Union-Find`

After exact MIH edges form the threshold graph $G_\tau = (V, E_\tau)$, `apple-photos-dedupe` partitions every connected component of size $\ge 3$ into **star subgraphs**:

1. Among unassigned unique nodes in the component, select the hub vertex $p^*$ with maximum unassigned neighbor weight $\sum_{v} |\mathrm{members}(v)|$ (tie-broken by highest sum of incident edge similarities $\sum_{v} s(p^*, v)$).
2. Form a cluster containing $p^*$ and only those unassigned neighbors $v$ with a direct edge $(p^*, v) \in E_\tau$ (so $s(p^*, v) \ge \tau$ for every member), recording the cluster similarity as $\min_{v} s(p^*, v)$.
3. Mark those nodes assigned and repeat until fewer than two unassigned nodes remain, then expand each unique node back to all underlying item IDs.

Every non-pivot item in a cluster is guaranteed to be within the threshold directly of the cluster's anchor, bounding the maximum pairwise Hamming diameter of any cluster to at most $2r$ instead of $k \cdot r$.

### 4. Tier 3: Temporal Video Keyframes (`VideoKeyframeHasher`)

Decoding entire video streams in software is prohibitively expensive. Tier 3 exploits container metadata and `VideoToolbox` hardware decode:

1. **Duration-sorted sliding window and star-pivot medoids ($O(V \log V + K)$)**: Videos are packed into flat unboxed `UInt64` register structs sorted by duration $T$ ascending, and parallel sliding-window workers break inner scans as soon as $T_B > \max(T_A + 1.5\text{ s}, \, T_A / 0.92)$. Candidate edges pass through the same star-pivot medoid partitioner as images so a shorter borderline clip cannot steal a higher-resolution duplicate pair.
2. **Normalized keyframe sampling**: `AVAssetImageGenerator` uses proportional IDR keyframe tolerances (`min(0.5 s, 0.08T)`) and `128 px` hardware decode to sample orientation-corrected frames at $t \in \{0.15T, \, 0.50T, \, 0.85T\}$ (deliberately avoiding $t = 0$, which is often a black fade-in frame) and computes all four dihedral `64`-bit `pHash` values per frame.
3. **Whole-clip rotational alignment**: Similarity averages bit agreement across all `192` bits (`3 × 64`) while enforcing a **single consistent rotation** $r \in C_4$ across all three timestamps so frame 1 at `90°` cannot spuriously combine with frame 2 at `270°`.

### 5. Deterministic Total-Order Keeper Election (`KeepPolicy`)

Given a duplicate cluster $S$ ($|S| \ge 2$), selecting the single **Keeper** reduces to finding the maximum element under a strict total order (`selectDuplicatesToStage`), evaluated as a lexicographic comparator tuple:

$$\mathrm{rank}(x) = \bigl(\neg x.\text{corrupt}, \; x.\text{locked}, \; x.\text{resTier}, \; x.\text{fidelity}, \; x.\text{mediaKind}, \; x.\text{pixels}, \; x.\text{bytes}, \; x.\text{hasGPS}, \; \pm x.\text{timestamp}, \; -x.\text{id}\bigr)$$

- **Decode safety & resolution-tier invariants**: Because $\neg x.\text{corrupt}$ is the highest-order bit and clusters containing zero readable assets abort staging (`keeperID == nil`), a damaged or truncated file can never displace an intact copy. Coarse resolution tiers (`>= 6 MP` > `>= 1.5 MP` > `>= 0.35 MP` > `< 0.35 MP`) precede format fidelity so a tiny `320 × 240` lossless PNG thumbnail can never displace a full-resolution camera HEIC or JPEG while preserving strict total ordering.
- **Format fidelity hierarchy**: Within the same resolution tier, `RAW / ProRAW / RAW+JPEG (4) > PNG / TIFF / BMP (3) > HEIC / AVIF (2) > JPEG / WebP / Lossy Video (1)`, followed by `Live Photo > Video > Still Photo`, exact pixel count ($W \times H$), byte size, GPS presence, capture timestamp (`Oldest` or `Newest`), and deterministic lexical `id` tie-breaking.

### 6. Systems Concurrency and SQLite WAL Persistence

- **Streaming catalog & bounded prefetch**: `PhotoLibraryScanner` streams `PHFetchResult` in `1,000`-item `autoreleasepool` batches (resolving warm SQLite cache hits synchronously with zero retained `PHAsset` objects and zero spawned `Task` overhead), maintains a rolling `128`-item `PHCachingImageManager` prefetch window that evicts finished batches to keep memory flat across `400k+` cold scans, defers `PHAssetResource` metadata calls strictly to matched duplicate clusters (~`95%` fewer `photolibraryd` XPC calls), and hydrates exact sizes and `SHA-256` verification asynchronously in the background after scan results appear. UI progress events pass through a lock-guarded `45 ms` monotonic-clock throttle (~`22 Hz`) to avoid flooding `@MainActor`.
- **Zero-copy SQLite WAL & compact binary signatures (`HashCacheStore`)**: Persistent actor wrapping `SQLite3` in `WAL` mode (`PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; sqlite3_busy_timeout(5000)`) with single-query bulk startup loading (`loadAll()`), direct raw-pointer `APD1` binary decoding into inline `SIMD4<UInt64>` signatures (zero intermediate `Data` or `[UInt64]` heap allocations, transparent legacy JSON fallback), pre-compiled `sqlite3_stmt` handles, and `500`-row `BEGIN IMMEDIATE ... COMMIT` batch writes. Cache updates clear stale `SHA-256` and `byte_size` columns whenever `mod_timestamp` changes and ignore `.corrupt` or `.skippedICloud` sentinels so transient cloud misses never poison future scans.

## Privacy and Security

- Runs inside the **macOS App Sandbox** with zero network client or server entitlements, zero telemetry, and zero third-party dependencies.
- **Allow iCloud downloads** is off by default so Macs using *Optimize Mac Storage* skip iCloud-only items without downloading originals. If you turn it on, macOS PhotoKit (`photolibraryd`) may fetch your own iCloud Photos originals from Apple during a scan.
- Hashes are cached locally in `~/Library/Containers/com.cwmoriarty.apple-photos-dedupe/Data/Library/Application Support/apple-photos-dedupe/hash_cache_v1.sqlite` (SQLite WAL mode) so repeat scans only process new or edited items.

See [SPEC.md](SPEC.md) for architecture details.

## License & Legal Notice

MIT License (provided "AS IS", without warranty of any kind). Keep regular backups of your photo library before deleting staged items inside Apple Photos or emptying macOS Trash. See [LICENSE](LICENSE).

apple-photos-dedupe is an independent open-source utility and is not affiliated with, sponsored by, or endorsed by Apple Inc. Apple, Apple Photos, macOS, and iCloud are trademarks of Apple Inc.
