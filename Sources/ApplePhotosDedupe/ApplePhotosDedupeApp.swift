import AppKit
import AVFoundation
import DedupeEngine
import SwiftUI

enum EcosystemPalette {
    /// milkweed.app green: #2d6a4f in Light mode, #74c69d in Dark mode.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return NSColor(srgbRed: 0x74 / 255.0, green: 0xc6 / 255.0, blue: 0x9d / 255.0, alpha: 1.0)
        } else {
            return NSColor(srgbRed: 0x2d / 255.0, green: 0x6a / 255.0, blue: 0x4f / 255.0, alpha: 1.0)
        }
    })

    static let onAccent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x0c / 255.0, green: 0x1f / 255.0, blue: 0x17 / 255.0, alpha: 1.0)
            : NSColor.white
    })

    static let softTint = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return NSColor(srgbRed: 0x74 / 255.0, green: 0xc6 / 255.0, blue: 0x9d / 255.0, alpha: 0.14)
        } else {
            return NSColor(srgbRed: 0x2d / 255.0, green: 0x6a / 255.0, blue: 0x4f / 255.0, alpha: 0.11)
        }
    })
}

@main
struct ApplePhotosDedupeApp: App {
    @State private var viewModel = ScanViewModel()

    var body: some Scene {
        WindowGroup("ApplePhotosDedupe") {
            MainWorkspaceView(viewModel: viewModel)
                .frame(minWidth: 1020, minHeight: 660)
                .tint(EcosystemPalette.accent)
                .task {
                    await viewModel.loadUserAlbumsIfAuthorized()
                }
        }
    }
}

struct MainWorkspaceView: View {
    @Bindable var viewModel: ScanViewModel
    @State private var confirmTrashAll = false
    @State private var loupeCandidate: CandidateAsset?

    var body: some View {
        NavigationSplitView {
            SidebarControlsView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 252, ideal: 272, max: 310)
        } content: {
            GroupListColumnView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 350)
        } detail: {
            DetailColumnContainerView(
                viewModel: viewModel,
                loupeCandidate: $loupeCandidate
            )
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if viewModel.isScanning {
                    Button(role: .cancel) {
                        viewModel.cancelScan()
                    } label: {
                        Label("Stop Scan", systemImage: "stop.circle")
                    }
                } else {
                    Button {
                        viewModel.startScan()
                    } label: {
                        Label(
                            viewModel.sourceMode == .photosLibrary ? "Scan Photos" : "Scan Folder",
                            systemImage: "magnifyingglass"
                        )
                    }
                    .keyboardShortcut("r", modifiers: [.command])
                }

                if viewModel.totalStageableCount > 0 {
                    Button {
                        if viewModel.sourceMode == .localFolder {
                            confirmTrashAll = true
                        } else {
                            Task { await viewModel.stageAllCandidates() }
                        }
                    } label: {
                        Label(
                            viewModel.sourceMode == .photosLibrary
                                ? "Stage \(viewModel.totalStageableCount) to Album"
                                : "Move \(viewModel.totalStageableCount) to Trash",
                            systemImage: viewModel.sourceMode == .photosLibrary ? "rectangle.stack.badge.plus" : "trash"
                        )
                    }
                    .disabled(viewModel.isScanning || viewModel.isStaging)
                }
            }
        }
        .confirmationDialog(
            "Move \(viewModel.totalStageableCount) duplicate files to Trash?",
            isPresented: $confirmTrashAll,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                Task { await viewModel.stageAllCandidates() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("At least one keeper file in every duplicate group stays untouched in its folder. Moved files can be restored from macOS Trash.")
        }
        .sheet(item: $loupeCandidate) { candidate in
            if let group = viewModel.selectedGroup,
               let keeper = group.assets.first(where: { $0.id == viewModel.activeKeeperID(for: group) })
            {
                LoupeComparisonSheet(
                    viewModel: viewModel,
                    group: group,
                    keeper: keeper,
                    candidate: candidate
                )
            }
        }
    }
}

// MARK: - Sidebar Controls

struct SidebarControlsView: View {
    @Bindable var viewModel: ScanViewModel
    @State private var showProtectedAlbums = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Source")
                        .font(.subheadline.weight(.medium))
                    Picker("Source", selection: $viewModel.sourceMode) {
                        ForEach(ScanSourceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if viewModel.sourceMode == .localFolder {
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(viewModel.selectedFolderURL?.lastPathComponent ?? "No folder chosen")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Choose…") {
                                viewModel.chooseFolder()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Detection")
                        .font(.subheadline.weight(.medium))

                    Picker("Algorithm", selection: $viewModel.algorithm) {
                        ForEach(PerceptualAlgorithm.allCases, id: \.self) { algo in
                            Text(algo.rawValue).tag(algo)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Similarity threshold")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(viewModel.similarity.rounded()))%")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(EcosystemPalette.accent)
                        }
                        Slider(value: $viewModel.similarity, in: 85...100, step: 1)
                    }

                    Toggle("Match 90°/180°/270° rotations", isOn: $viewModel.matchRotations)
                        .font(.callout)
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Keep Rules & Safety")
                        .font(.subheadline.weight(.medium))

                    Toggle("Never stage Favorites", isOn: $viewModel.protectFavorites)
                        .font(.callout)

                    if viewModel.sourceMode == .photosLibrary {
                        Toggle("Allow iCloud downloads", isOn: $viewModel.allowICloudDownloads)
                            .font(.callout)
                            .help("Off by default so Optimize Mac Storage items stay in iCloud unless needed.")
                    }

                    Picker("Tie-breaker", selection: $viewModel.timePreference) {
                        ForEach(TimestampPreference.allCases, id: \.self) { pref in
                            Text(pref.rawValue).tag(pref)
                        }
                    }

                    if viewModel.sourceMode == .photosLibrary && !viewModel.availableAlbums.isEmpty {
                        DisclosureGroup("Protected albums (\(viewModel.protectedAlbumIDs.count))", isExpanded: $showProtectedAlbums) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(viewModel.availableAlbums) { album in
                                    Toggle(
                                        isOn: Binding(
                                            get: { viewModel.protectedAlbumIDs.contains(album.id) },
                                            set: { enabled in
                                                if enabled {
                                                    viewModel.protectedAlbumIDs.insert(album.id)
                                                } else {
                                                    viewModel.protectedAlbumIDs.remove(album.id)
                                                }
                                            }
                                        )
                                    ) {
                                        Text(album.title)
                                            .font(.caption)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }
                        .font(.caption)
                    }
                }

                Divider()

                SummaryStatsCard(viewModel: viewModel)
            }
            .padding(16)
        }
    }
}

struct SummaryStatsCard: View {
    let viewModel: ScanViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SummaryMetricRow(label: "Scanned items", value: "\(viewModel.scannedAssetCount)")
            if viewModel.cacheHitCount > 0 {
                SummaryMetricRow(label: "SQLite cache hits", value: "\(viewModel.cacheHitCount)")
            }
            SummaryMetricRow(label: "Duplicate groups", value: "\(viewModel.groups.count)")
            SummaryMetricRow(label: "Candidates to stage", value: "\(viewModel.totalStageableCount)")
            SummaryMetricRow(
                label: "Reclaimable space",
                value: ByteCountFormatter.string(fromByteCount: viewModel.totalReclaimableBytes, countStyle: .file),
                highlight: true
            )
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

struct SummaryMetricRow: View {
    let label: String
    let value: String
    var highlight: Bool = false

    var body: some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(highlight ? EcosystemPalette.accent : .primary)
        }
    }
}

// MARK: - Middle Column: Duplicate Group List

struct GroupListColumnView: View {
    @Bindable var viewModel: ScanViewModel

    var body: some View {
        Group {
            if viewModel.groups.isEmpty {
                ContentUnavailableView(
                    viewModel.hasCompletedScan ? "No Duplicates Found" : "No Groups Yet",
                    systemImage: viewModel.hasCompletedScan ? "checkmark.circle" : "photo.on.rectangle.angled",
                    description: Text(
                        viewModel.hasCompletedScan
                            ? "Try lowering the similarity slider to inspect looser matches."
                            : "Start a scan to group exact and visually similar photos and videos."
                    )
                )
            } else {
                List(viewModel.groups, selection: $viewModel.selectedGroupID) { group in
                    GroupListRowView(viewModel: viewModel, group: group)
                        .tag(group.id)
                }
            }
        }
        .navigationTitle("Duplicate Groups")
    }
}

struct GroupListRowView: View {
    let viewModel: ScanViewModel
    let group: DuplicateGroup

    private var keeper: CandidateAsset? {
        let kID = viewModel.activeKeeperID(for: group)
        return group.assets.first(where: { $0.id == kID }) ?? group.assets.first
    }

    var body: some View {
        HStack(spacing: 10) {
            if let keeper {
                AssetThumbnailView(viewModel: viewModel, asset: keeper, pixelSize: 120)
                    .frame(width: 48, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(keeper?.filename ?? "Duplicate Group")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(group.matchTier == .exactSHA256 ? "Exact" : "\(group.similarityPercent)%")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(EcosystemPalette.accent)
                    Text("· \(group.assets.count) items")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(
                        ByteCountFormatter.string(
                            fromByteCount: group.reclaimableBytes(
                                overrideKeeperID: viewModel.activeKeeperID(for: group),
                                protectFavorites: viewModel.protectFavorites
                            ),
                            countStyle: .file
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Detail Column: Banners, Progress, and Contact-Sheet Comparison

struct DetailColumnContainerView: View {
    @Bindable var viewModel: ScanViewModel
    @Binding var loupeCandidate: CandidateAsset?

    var body: some View {
        VStack(spacing: 0) {
            if let progress = viewModel.progress, viewModel.isScanning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(progress.phase)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if progress.total > 0 {
                            Text("\(progress.completed) / \(progress.total)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    ProgressView(value: progress.fraction)
                }
                .padding(12)
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }

            if let status = viewModel.statusBanner {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(EcosystemPalette.accent)
                    Text(status)
                        .font(.callout)
                    Spacer()
                    if viewModel.sourceMode == .photosLibrary {
                        Button("Open Apple Photos") {
                            viewModel.openPhotosApp()
                        }
                        .controlSize(.small)
                    }
                    Button {
                        viewModel.statusBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss status message")
                }
                .padding(12)
                .background(EcosystemPalette.softTint)
                Divider()
            }

            if let err = viewModel.errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.callout)
                    Spacer()
                    if viewModel.photosAccessDenied {
                        Button("Open Privacy Settings") {
                            viewModel.openPhotosPrivacySettings()
                        }
                        .controlSize(.small)
                    }
                    Button {
                        viewModel.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error message")
                }
                .padding(12)
                .background(Color.orange.opacity(0.12))
                Divider()
            }

            if let group = viewModel.selectedGroup {
                GroupContactSheetView(
                    viewModel: viewModel,
                    group: group,
                    loupeCandidate: $loupeCandidate
                )
            } else {
                EmptyScanLandingView(viewModel: viewModel)
            }
        }
    }
}

struct EmptyScanLandingView: View {
    let viewModel: ScanViewModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.stack")
                .font(.system(size: 42, weight: .regular))
                .foregroundStyle(EcosystemPalette.accent)

            Text(viewModel.sourceMode == .photosLibrary ? "Ready to scan Apple Photos" : "Ready to scan a local folder")
                .font(.title2.weight(.medium))

            Text(
                viewModel.sourceMode == .photosLibrary
                    ? "Scans locally on your Mac, keeps the highest-quality photo in each group, and stages duplicates into the \"\(PhotoAlbumStager.defaultAlbumTitle)\" album."
                    : "Scans images and videos locally in your selected folder and keeps at least one intact original in every group."
            )
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)

            Button {
                viewModel.startScan()
            } label: {
                Label(
                    viewModel.sourceMode == .photosLibrary ? "Scan Apple Photos" : "Choose Folder & Scan",
                    systemImage: "magnifyingglass"
                )
                .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(viewModel.isScanning)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

struct GroupContactSheetView: View {
    let viewModel: ScanViewModel
    let group: DuplicateGroup
    @Binding var loupeCandidate: CandidateAsset?
    @State private var confirmTrashGroup = false

    private var activeKeeperID: String {
        viewModel.activeKeeperID(for: group)
    }

    private var stageableCount: Int {
        viewModel.stageableAssets(for: group).count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(group.matchTier.rawValue) · \(group.similarityPercent)% similarity")
                            .font(.headline.weight(.medium))
                        Text("\(group.assets.count) items in group · 1 keeper locked, \(stageableCount) eligible to stage")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if let firstCandidate = group.assets.first(where: { $0.id != activeKeeperID }) {
                        Button {
                            loupeCandidate = firstCandidate
                        } label: {
                            Label("Loupe Compare", systemImage: "plus.magnifyingglass")
                        }
                    }

                    if stageableCount > 0 {
                        Button {
                            if viewModel.sourceMode == .localFolder {
                                confirmTrashGroup = true
                            } else {
                                Task { await viewModel.stageGroup(group) }
                            }
                        } label: {
                            Text(
                                viewModel.sourceMode == .photosLibrary
                                    ? "Stage \(stageableCount) to \"\(PhotoAlbumStager.defaultAlbumTitle)\""
                                    : "Move \(stageableCount) to Trash"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isStaging)
                    }
                }

                Divider()

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 280, maximum: 420), spacing: 16)],
                    spacing: 16
                ) {
                    ForEach(group.assets) { asset in
                        AssetContactCardView(
                            viewModel: viewModel,
                            group: group,
                            asset: asset,
                            isKeeper: asset.id == activeKeeperID,
                            onCompare: { loupeCandidate = asset }
                        )
                    }
                }
            }
            .padding(20)
        }
        .confirmationDialog(
            "Move \(stageableCount) duplicate \(stageableCount == 1 ? "file" : "files") in this group to Trash?",
            isPresented: $confirmTrashGroup,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                Task { await viewModel.stageGroup(group) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct AssetContactCardView: View {
    let viewModel: ScanViewModel
    let group: DuplicateGroup
    let asset: CandidateAsset
    let isKeeper: Bool
    let onCompare: () -> Void

    private var isProtectedNonKeeper: Bool {
        !isKeeper && (asset.inProtectedAlbum || (viewModel.protectFavorites && asset.isFavorite))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AssetThumbnailView(viewModel: viewModel, asset: asset, pixelSize: 560)
                .aspectRatio(4.0 / 3.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                Text(asset.filename)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                statusBadge
            }

            HStack(spacing: 6) {
                Text("\(asset.pixelWidth)×\(asset.pixelHeight) (\(asset.megapixelsText))")
                Text("·")
                Text(asset.formatFidelity.label)
                Text("·")
                Text(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))
                if asset.isFavorite {
                    Text("· Favorite")
                }
                if asset.hasLocation {
                    Text("· GPS")
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)

            if asset.isCorrupt {
                Label("Corrupt or unreadable image data — cannot be keeper", systemImage: "exclamationmark.octagon")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if !isKeeper {
                HStack(spacing: 8) {
                    Button("Set as Keeper") {
                        viewModel.setKeeper(asset, in: group)
                    }
                    .controlSize(.small)

                    Button("Compare with Keeper") {
                        onCompare()
                    }
                    .controlSize(.small)
                }
            } else {
                Text("Locked as group keeper — stays untouched.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isKeeper ? EcosystemPalette.accent : Color.primary.opacity(0.10),
                    lineWidth: isKeeper ? 2 : 1
                )
        )
    }

    @ViewBuilder
    private var statusBadge: some View {
        if isKeeper {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                Text("Keep")
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(EcosystemPalette.accent)
            .foregroundStyle(EcosystemPalette.onAccent)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else if isProtectedNonKeeper {
            Text("Protected")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.15))
                .foregroundStyle(.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else {
            Text(viewModel.sourceMode == .photosLibrary ? "Stage → Review" : "Candidate")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.16))
                .foregroundStyle(.orange)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }
}

struct AssetThumbnailView: View {
    let viewModel: ScanViewModel
    let asset: CandidateAsset
    let pixelSize: Int
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.primary.opacity(0.05))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else if asset.isCorrupt {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task(id: asset.id) {
            image = await viewModel.thumbnail(for: asset, targetPixelSize: pixelSize)
        }
    }
}

// MARK: - Side-by-Side Synchronized Loupe Comparison Sheet

struct LoupeComparisonSheet: View {
    let viewModel: ScanViewModel
    let group: DuplicateGroup
    let keeper: CandidateAsset
    let candidate: CandidateAsset

    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Side-by-Side Loupe")
                    .font(.headline.weight(.medium))

                Divider()
                    .frame(height: 18)

                HStack(spacing: 8) {
                    Text("Zoom")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $zoom, in: 1.0...4.0, step: 0.25)
                        .frame(width: 140)
                    Text(String(format: "%.2f×", zoom))
                        .font(.caption.monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                    if zoom > 1.0 || panOffset != .zero {
                        Button("Reset") {
                            zoom = 1.0
                            panOffset = .zero
                            dragStartOffset = .zero
                        }
                        .controlSize(.small)
                    }
                }

                Spacer()

                if !candidate.isCorrupt {
                    Button("Make \(candidate.filename) Keeper") {
                        viewModel.setKeeper(candidate, in: group)
                        dismiss()
                    }
                }

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(16)

            Divider()

            HStack(spacing: 1) {
                LoupePaneView(
                    viewModel: viewModel,
                    asset: keeper,
                    roleLabel: "Keeper",
                    isKeeper: true,
                    zoom: zoom,
                    panOffset: panOffset,
                    onDrag: { translation in
                        panOffset = CGSize(
                            width: dragStartOffset.width + translation.width,
                            height: dragStartOffset.height + translation.height
                        )
                    },
                    onDragEnd: {
                        dragStartOffset = panOffset
                    }
                )

                Divider()

                LoupePaneView(
                    viewModel: viewModel,
                    asset: candidate,
                    roleLabel: "Candidate",
                    isKeeper: false,
                    zoom: zoom,
                    panOffset: panOffset,
                    onDrag: { translation in
                        panOffset = CGSize(
                            width: dragStartOffset.width + translation.width,
                            height: dragStartOffset.height + translation.height
                        )
                    },
                    onDragEnd: {
                        dragStartOffset = panOffset
                    }
                )
            }
            .frame(minWidth: 880, minHeight: 520)
        }
        .tint(EcosystemPalette.accent)
    }
}

struct LoupePaneView: View {
    let viewModel: ScanViewModel
    let asset: CandidateAsset
    let roleLabel: String
    let isKeeper: Bool
    let zoom: CGFloat
    let panOffset: CGSize
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black.opacity(0.88)
                AssetThumbnailView(viewModel: viewModel, asset: asset, pixelSize: 1400)
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(zoom)
                    .offset(panOffset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .gesture(
                DragGesture()
                    .onChanged { val in onDrag(val.translation) }
                    .onEnded { _ in onDragEnd() }
            )

            HStack {
                Text(roleLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isKeeper ? EcosystemPalette.accent : .orange)
                Text(asset.filename)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                Text("\(asset.pixelWidth)×\(asset.pixelHeight) · \(asset.formatFidelity.label) · \(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}
