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

## Technical Advantages

- **Stratified $O(1)$ I/O filtering before full reads**: Local files are bucketed by byte length from filesystem metadata first; size collisions read only `8 KB` (`4 KB` head and `4 KB` tail slices) before streaming full $O(B)$ `64 KB`-chunked `SHA-256`, keeping memory usage constant even on multi-gigabyte video files.
- **Complementary frequency, gradient, wavelet, and neural representations**: Pairs `64`-bit integer perceptual digests (`pHash`, `dHash`, `wHash` evaluated in $O(1)$ via bitwise `XOR` and hardware `popcount`) with L2-normalized `Apple Vision` embedding vectors evaluated via SIMD dot products (`vDSP_dotpr`).
- **Exact $C_4$ rotation symmetry**: Every image and video keyframe signature is pre-computed across the cyclic rotation group $\{0^\circ, 90^\circ, 180^\circ, 270^\circ\}$ and evaluated symmetrically so scan order never changes similarity scores.
- **Metric-tree pruning without single-linkage drift**: A Burkhard-Keller tree (BK-tree) prunes Hamming range queries via the triangle inequality during live threshold adjustments, while **star-pivot graph partitioning** avoids the transitive chaining defect of naive `Union-Find` connected components on photo bursts.
- **Decode-verified total-order keeper selection**: Primary image streams must decode cleanly before ranking, and keeper election evaluates a strict total-order tuple so parallel thread completion order cannot change which file is kept.
- **Bounded concurrency and amortized $O(1)$ rescans**: A sliding-window task pool caps concurrent media decodes to $\min(8, \text{CPU cores})$, UI bitmaps live in a size-bounded `256 MB` `NSCache`, and reused SQLite WAL prepared statements persist signatures across runs without caching transient errors.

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

Each file is decoded via `ImageIO` (`kCGImageSourceCreateThumbnailFromImageAlways`) or PhotoKit (`.highQualityFormat`) to a bounded `512 × 512` bitmap with EXIF orientation transforms applied (swapping width and height for EXIF orientations `5..8`). The image is resampled onto a `32 × 32` grayscale luminance matrix $G^{(0)} \in \mathbb{R}^{32 \times 32}$, and the three `90°` rotations $G^{(90)}, G^{(180)}, G^{(270)}$ are generated directly in memory by index permutation:

$$G^{(90)}_{c, \, 31 - r} = G^{(0)}_{r, c}, \qquad G^{(180)}_{31 - r, \, 31 - c} = G^{(0)}_{r, c}, \qquad G^{(270)}_{31 - c, \, r} = G^{(0)}_{r, c}$$

#### Four Selectable Encoders

1. **`pHash` (`64`-bit 2D Type-II Discrete Cosine Transform)**:
   Computes the separable 2D-DCT on $G \in \mathbb{R}^{32 \times 32}$ via two `Accelerate` `vDSP_mmul` matrix multiplications using a precomputed orthonormal cosine basis $B \in \mathbb{R}^{32 \times 32}$:

   $$C = B \, G \, B^{\mathsf{T}}, \qquad B_{u, x} = \alpha_u \cos\!\left(\frac{\pi (2x + 1) u}{64}\right)$$

   Lossy JPEG/HEIC compression discards high spatial frequencies (large $u, v$) while preserving low frequencies near the top-left `8 × 8` submatrix. Coefficient $C_{0,0}$ (the DC average luminance) is deliberately excluded and replaced by $C_{0,8}$, yielding `64` zero-mean AC coefficients $\{c_0, \dots, c_{63}\}$. Setting bit $k = 1$ iff $c_k > \mathrm{median}(c)$ makes the resulting `UInt64` invariant to any positive affine brightness shift $G' = aG + b$ ($a > 0$), because adding $b$ alters only $C_{0,0}$ and multiplying by $a$ scales all AC terms and their median equally.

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

### 3. Metric BK-Tree Indexing and Star-Pivot Partitioning (`BKTreeClusterer`)

Once $N$ items are hashed, grouping them requires two choices: how to find pairs within Hamming radius $r$ without $O(N^2)$ comparisons on every UI slider drag, and how to turn pairwise edges into clusters without collapsing continuous photo bursts.

#### BK-Tree Triangle-Inequality Pruning

Hamming distance on `{0, 1}^64` is a metric: it is non-negative, symmetric, zero iff $x = y$, and obeys the triangle inequality $d(x, z) \le d(x, y) + d(y, z)$. A **BK-tree** stores canonical `0°` hashes at nodes where each child edge is labeled by its exact integer Hamming distance $w \in \{1, \dots, 64\}$ to the parent.

When querying a hash $q$ with maximum allowed bit distance $r$, if the current node $u$ has distance $d = d(q, u)$, any descendant $z$ in a subtree at edge weight $w = d(u, \text{child})$ satisfies $|d - w| \le d(q, z)$ by the reverse triangle inequality. The search therefore prunes every child branch outside the closed interval:

$$w \in [\max(0, \, d - r), \; d + r]$$

For tight duplicate thresholds ($88\%\text{–}100\%$, i.e., $r \le 7$ bits out of `64`), only a small fraction of tree branches are visited, enabling live off-main-thread re-clustering as you drag the similarity slider.

#### Star-Pivot Graph Partitioning vs. Single-Linkage `Union-Find`

A common bug in duplicate finders is clustering the threshold graph $G_\tau = (V, E_\tau)$ using connected components (`Disjoint-Set` / `Union-Find`). Connected components compute the **transitive closure** of similarity: in a panning or burst sequence $P_0, P_1, \dots, P_k$ where each adjacent pair differs by $5$ bits ($92\%$ similar) while $P_0$ and $P_k$ differ by $28$ bits ($56\%$ similar), `Union-Find` merges all $k + 1$ distinct shots into one giant cluster and stages $k$ of them as duplicates.

PhotosDedupe prevents transitive drift by partitioning each connected component of size $\ge 3$ into **star subgraphs**:

1. Among unassigned vertices in the component, select the medoid/hub vertex $p^*$ with maximum unassigned degree $\deg(p^*)$ (tie-broken by highest sum of incident edge similarities $\sum_{v} s(p^*, v)$).
2. Form a cluster containing $p^*$ and only those unassigned neighbors $v$ with a direct edge $(p^*, v) \in E_\tau$ (so $s(p^*, v) \ge \tau$ for every member), recording the cluster similarity as $\min_{v} s(p^*, v)$.
3. Mark those vertices assigned and repeat on any remaining unassigned vertices in the component until fewer than two remain.

Every non-pivot item in a cluster is guaranteed to be within the threshold directly of the cluster's anchor, bounding the maximum pairwise Hamming diameter of any cluster to at most $2r$ instead of $k \cdot r$.

### 4. Tier 3: Temporal Video Keyframes (`VideoKeyframeHasher`)

Decoding entire video streams in software is prohibitively expensive. Tier 3 exploits container metadata and `VideoToolbox` hardware decode:

1. **Duration tolerance pre-filter**: Pairs $(A, B)$ are rejected in $O(1)$ time unless $|T_A - T_B| \le \max(1.5\text{ s}, \, 0.08 \max(T_A, T_B))$.
2. **Normalized keyframe sampling**: `AVAssetImageGenerator` extracts orientation-corrected `512 px` frames at $t \in \{0.15T, \, 0.50T, \, 0.85T\}$ (deliberately avoiding $t = 0$, which is often a black fade-in frame) and computes all four dihedral `64`-bit `pHash` values per frame.
3. **Whole-clip rotational alignment**: Similarity averages bit agreement across all `192` bits (`3 × 64`) while enforcing a **single consistent rotation** $r \in C_4$ across all three timestamps so frame 1 at `90°` cannot spuriously combine with frame 2 at `270°`.

### 5. Deterministic Total-Order Keeper Election (`KeepPolicy`)

Given a duplicate cluster $S$ ($|S| \ge 2$), selecting the single **Keeper** reduces to finding the maximum element under a strict total order (`selectDuplicatesToStage`), evaluated as a lexicographic comparator tuple:

$$\mathrm{rank}(x) = \bigl(\neg x.\text{corrupt}, \; x.\text{locked}, \; x.\text{fidelity}, \; x.\text{mediaKind}, \; x.\text{pixels}, \; x.\text{bytes}, \; x.\text{hasGPS}, \; \pm x.\text{timestamp}, \; -x.\text{id}\bigr)$$

- **Decode safety invariant**: Because $\neg x.\text{corrupt}$ is the highest-order bit and clusters containing zero readable assets abort staging (`keeperID == nil`), a damaged or truncated file can never displace an intact copy, and at least one readable file always remains unstaged.
- **Format fidelity hierarchy**: `RAW / ProRAW (4) > PNG / TIFF / BMP (3) > HEIC / AVIF (2) > JPEG / WebP / Lossy Video (1)`, followed by `Live Photo > Video > Still Photo`, pixel count ($W \times H$), byte size, GPS presence, capture timestamp (`Oldest` or `Newest`), and deterministic lexical `id` tie-breaking.

### 6. Systems Concurrency and SQLite WAL Persistence

- **Bounded sliding-window task pool**: `PhotoLibraryScanner` launches at most $W = \min(8, \text{activeProcessorCount})$ concurrent child tasks in a structured `withThrowingTaskGroup`, enqueuing index $i + W$ only as task $i$ finishes. Peak decode memory scales as $O(W)$ rather than $O(N)$, and UI progress events pass through a lock-guarded `45 ms` monotonic-clock throttle (~`22 Hz`) to avoid flooding `@MainActor`.
- **SQLite Write-Ahead Logging (`HashCacheStore`)**: Persistent actor wrapping `SQLite3` in `WAL` mode (`PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;`) with pre-compiled `sqlite3_stmt` handles (`sqlite3_reset` + `sqlite3_clear_bindings`) and `250`-row `BEGIN IMMEDIATE ... COMMIT` batch writes. Cache lookups validate `(asset_id, mod_timestamp, byte_size)` and ignore `.corrupt` or `.skippedICloud` sentinels so transient cloud misses never poison future scans.

## Privacy and Security

- Runs inside the **macOS App Sandbox** with zero network client or server entitlements, zero telemetry, and zero third-party dependencies.
- **Allow iCloud downloads** is off by default so Macs using *Optimize Mac Storage* skip iCloud-only items without downloading originals. If you turn it on, macOS PhotoKit (`photolibraryd`) may fetch your own iCloud Photos originals from Apple during a scan.
- Hashes are cached locally in `~/Library/Containers/com.cwmoriarty.apple-photos-dedupe/Data/Library/Application Support/PhotosDedupe/hash_cache_v1.sqlite` (SQLite WAL mode) so repeat scans only process new or edited items.

See [SPEC.md](SPEC.md) for architecture details.

## License

MIT License. See [LICENSE](LICENSE).
