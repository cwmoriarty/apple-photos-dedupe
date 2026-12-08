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

See [SPEC.md](SPEC.md) for the detection pipeline and architecture details.

## License

MIT License. See [LICENSE](LICENSE).
