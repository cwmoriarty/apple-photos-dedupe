# ApplePhotosDedupe

ApplePhotosDedupe is a native macOS app (`macOS 15+`) that finds exact and near-duplicate photos, Live Photos, and videos inside Apple Photos or local folders. It keeps the sharpest copy in each group and adds redundant copies to a **Review Duplicates** album in Apple Photos so nothing is deleted automatically.

- **Website**: https://cwmoriarty.com/apple-photos-dedupe/
- **Privacy Policy**: https://cwmoriarty.com/apple-photos-dedupe/privacy.html
- **Latest Release**: https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest

## Quick Start for Mac Users

1. Download **`ApplePhotosDedupe-1.0.0.dmg`** from [Releases](https://github.com/cwmoriarty/apple-photos-dedupe/releases/latest) and drag **ApplePhotosDedupe** into **Applications**.
2. Open **ApplePhotosDedupe**, click **Scan Apple Photos**, and allow Photos access when macOS asks.
3. Inspect duplicate groups side by side (adjusting the **Similarity** slider or clicking **Loupe Compare** if needed), then click **Stage to Album**.
4. Open **Apple Photos**, inspect the **Review Duplicates** album, and delete staged copies whenever you are ready.

To scan a folder on disk instead of Apple Photos, switch **Source** in the left sidebar to **Local Folder**, choose a folder, and click **Scan Folder**. Non-keeper duplicates in local folders are moved to macOS Trash only after you confirm.

## How Keep Rules Work

At least one intact, readable file in every duplicate group always stays untouched as the **Keeper**. Ties break in this fixed order:

1. **Protected locks**: Favorites and photos inside any user-selected **Protected Albums** are locked and never staged.
2. **Decode health**: Corrupt or unreadable files are flagged and never chosen as keeper.
3. **Resolution and format fidelity**: Higher pixel count wins first, followed by lossless fidelity (`RAW > PNG/TIFF > HEIC > JPEG`) and paired Live Photos over flattened stills.
4. **File size and metadata**: Higher byte size, presence of GPS coordinates, and original capture timestamp (`Oldest` by default, or `Newest`).

You can override the chosen keeper in any group with one click (**Set as Keeper**).

## Privacy and Security

- Runs inside the **macOS App Sandbox** with zero network entitlements, zero telemetry, and zero third-party dependencies.
- **Allow iCloud downloads** is off by default so Macs using *Optimize Mac Storage* do not download originals from iCloud unless you turn it on.
- Hashes are cached locally in `~/Library/Containers/com.cwmoriarty.apple-photos-dedupe/Data/Library/Application Support/ApplePhotosDedupe/hash_cache_v1.sqlite` (SQLite WAL mode) so repeat scans only process new or edited items.

## Build from Source

Run the unit and integration test suite:

```bash
swift test
```

Package and launch an ad-hoc signed local app bundle (no Xcode project required):

```bash
SIGNING_MODE=adhoc ./Scripts/package_app.sh release
open ./ApplePhotosDedupe.app
```

Build a Universal (`arm64` and `x86_64`) Developer ID signed and Apple-notarized release in `dist/`:

```bash
./Scripts/sign-and-notarize.sh
```

Archive and upload a Mac App Store / TestFlight build:

```bash
./Scripts/upload_testflight.sh
```

See [SPEC.md](SPEC.md) for the detection pipeline and architecture details.

## License

MIT License. See [LICENSE](LICENSE).
