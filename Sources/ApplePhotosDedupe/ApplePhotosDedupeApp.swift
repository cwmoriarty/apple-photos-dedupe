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

    private static var windowTitle: String {
        if let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !display.isEmpty
        {
            return display
        }
        return "apple-photos-dedupe"
    }

    var body: some Scene {
        WindowGroup(Self.windowTitle) {
            MainWorkspaceView(viewModel: viewModel)
                .frame(minWidth: 1040, minHeight: 680)
                .tint(EcosystemPalette.accent)
                .task {
                    await viewModel.loadUserAlbumsIfAuthorized()
                }
        }
        .commands {
            CommandGroup(after: .saveItem) {
                Button("Export JSON Report…") {
                    viewModel.exportReport(format: .json)
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.groups.isEmpty || viewModel.isScanning || viewModel.isModalPanelOpen)

                Button("Export CSV Report…") {
                    viewModel.exportReport(format: .csv)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.groups.isEmpty || viewModel.isScanning || viewModel.isModalPanelOpen)
            }

            CommandMenu("Triage") {
                Button(viewModel.loupeCandidate == nil ? "Loupe Compare" : "Close Loupe") {
                    viewModel.toggleLoupeForSelectedGroup()
                }
                .keyboardShortcut("y", modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || viewModel.primaryTriageCandidateForSelectedGroup == nil)

                Button(
                    viewModel.sourceMode == .photosLibrary
                        ? "Stage Selected Group"
                        : "Move Selected Group to Trash…"
                ) {
                    viewModel.triggerStageSelectedGroup()
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || !viewModel.canStageSelectedGroup || viewModel.isStaging || viewModel.isScanning)

                Button("Skip or Include Candidate") {
                    viewModel.toggleSkipPrimaryCandidateInSelectedGroup()
                }
                .keyboardShortcut("k", modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || !viewModel.canToggleSkipInSelectedGroup)

                Divider()

                Button("Previous Duplicate Group") {
                    viewModel.selectPreviousGroup()
                }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || viewModel.groups.count < 2)

                Button("Next Duplicate Group") {
                    viewModel.selectNextGroup()
                }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || viewModel.groups.count < 2)
            }
        }
    }
}

struct MainWorkspaceView: View {
    @Bindable var viewModel: ScanViewModel
    @State private var confirmTrashAll = false

    var body: some View {
        NavigationSplitView {
            SidebarControlsView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 256, ideal: 276, max: 316)
        } content: {
            GroupListColumnView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 256, ideal: 296, max: 360)
        } detail: {
            DetailColumnContainerView(viewModel: viewModel)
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

                if !viewModel.groups.isEmpty {
                    Menu {
                        Button("Export CSV (.csv)…") {
                            viewModel.exportReport(format: .csv)
                        }
                        Button("Export JSON (.json)…") {
                            viewModel.exportReport(format: .json)
                        }
                    } label: {
                        Label("Export Report", systemImage: "square.and.arrow.up")
                    }
                    .help("Export a dry-run CSV or JSON report of duplicate groups")
                    .disabled(viewModel.isScanning)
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
        .sheet(item: $viewModel.loupeCandidate) { candidate in
            if let group = viewModel.selectedGroup {
                LoupeComparisonSheet(
                    viewModel: viewModel,
                    groupID: group.id,
                    fallbackGroup: group,
                    initialCandidate: candidate
                )
            }
        }
        .onKeyPress { press in
            handleSingleKeyTriage(press)
        }
    }

    private func handleSingleKeyTriage(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty,
              !viewModel.isModalPanelOpen,
              viewModel.loupeCandidate == nil,
              !confirmTrashAll,
              !viewModel.confirmTrashSelectedGroup,
              !Self.isEditingTextInput()
        else {
            return .ignored
        }

        if press.key == .space {
            guard viewModel.primaryTriageCandidateForSelectedGroup != nil else { return .ignored }
            viewModel.toggleLoupeForSelectedGroup()
            return .handled
        }

        switch press.characters.lowercased() {
        case "s":
            guard viewModel.canStageSelectedGroup, !viewModel.isStaging, !viewModel.isScanning else { return .ignored }
            viewModel.triggerStageSelectedGroup()
            return .handled
        case "k":
            guard viewModel.canToggleSkipInSelectedGroup else { return .ignored }
            viewModel.toggleSkipPrimaryCandidateInSelectedGroup()
            return .handled
        case "[":
            guard viewModel.groups.count >= 2 else { return .ignored }
            viewModel.selectPreviousGroup()
            return .handled
        case "]":
            guard viewModel.groups.count >= 2 else { return .ignored }
            viewModel.selectNextGroup()
            return .handled
        default:
            return .ignored
        }
    }

    private static func isEditingTextInput() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        if let text = responder as? NSText {
            return text.isEditable
        }
        return responder is NSTextField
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
                    Text("Keep Rules and Safety")
                        .font(.subheadline.weight(.medium))

                    Toggle("Never stage Favorites", isOn: $viewModel.protectFavorites)
                        .font(.callout)

                    if viewModel.sourceMode == .photosLibrary {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Allow iCloud downloads", isOn: $viewModel.allowICloudDownloads)
                                .font(.callout)
                                .help("Off by default so Optimize Mac Storage items stay in iCloud unless needed.")
                            if viewModel.needsICloudRescanHint {
                                Text("Run Scan Photos again to apply this iCloud setting.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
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
            if viewModel.skippedICloudCount > 0 {
                SummaryMetricRow(label: "iCloud-only skipped", value: "\(viewModel.skippedICloudCount)")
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
        VStack(spacing: 0) {
            if !viewModel.groups.isEmpty {
                HStack(spacing: 8) {
                    Text("Sort")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Sort", selection: $viewModel.sortOrder) {
                        ForEach(GroupSortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }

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

    private var fullyStaged: Bool {
        viewModel.isGroupFullyStaged(group)
    }

    var body: some View {
        HStack(spacing: 10) {
            if let keeper {
                AssetThumbnailView(viewModel: viewModel, asset: keeper, pixelSize: 120)
                    .frame(width: 48, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(keeper?.filename ?? "Duplicate Group")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if fullyStaged {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(EcosystemPalette.accent)
                    }
                }
                HStack(spacing: 6) {
                    Text(group.matchTier == .exactSHA256 ? "Exact" : "\(group.similarityPercent)%")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(EcosystemPalette.accent)
                    Text("· \(group.assets.count) items")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(
                        fullyStaged
                            ? "Staged"
                            : ByteCountFormatter.string(
                                fromByteCount: viewModel.reclaimableBytes(for: group),
                                countStyle: .file
                            )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Detail Column: Banners, Progress, and Contact-Sheet Comparison

struct DetailColumnContainerView: View {
    @Bindable var viewModel: ScanViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let progress = viewModel.progress, viewModel.isScanning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if progress.total == 0 || progress.completed >= progress.total {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(progress.phase)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if progress.total > 0 {
                            Text("\(progress.completed) / \(progress.total)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Button("Stop") {
                            viewModel.cancelScan()
                        }
                        .controlSize(.mini)
                    }
                    if progress.total > 0 && progress.completed < progress.total {
                        ProgressView(value: progress.fraction)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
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
                    group: group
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
            Image(systemName: viewModel.hasCompletedScan ? "checkmark.circle" : "photo.stack")
                .font(.system(size: 42, weight: .regular))
                .foregroundStyle(EcosystemPalette.accent)

            Text(
                viewModel.hasCompletedScan
                    ? "Scan complete — no duplicates found"
                    : (viewModel.sourceMode == .photosLibrary ? "Ready to scan Apple Photos" : "Ready to scan a local folder")
            )
            .font(.title2.weight(.medium))

            Text(landingDescription)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)

            Button {
                viewModel.startScan()
            } label: {
                Label(
                    viewModel.hasCompletedScan
                        ? "Scan Again"
                        : (viewModel.sourceMode == .photosLibrary ? "Scan Apple Photos" : "Choose Folder and Scan"),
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

    private var landingDescription: String {
        if viewModel.hasCompletedScan {
            if viewModel.skippedICloudCount > 0 {
                return "Scanned \(viewModel.scannedAssetCount) items (\(viewModel.skippedICloudCount) iCloud-only items skipped). Turn on Allow iCloud downloads in the sidebar or lower the similarity slider to inspect more matches."
            }
            return "Scanned \(viewModel.scannedAssetCount) items at \(Int(viewModel.similarity.rounded()))% similarity. Try lowering the similarity slider in the sidebar to check looser matches."
        }
        return viewModel.sourceMode == .photosLibrary
            ? "Scans locally on your Mac, keeps the highest-quality photo in each group, and stages duplicates into the \"\(PhotoAlbumStager.defaultAlbumTitle)\" album."
            : "Scans images and videos locally in your selected folder and keeps at least one intact original in every group."
    }
}

struct GroupContactSheetView: View {
    @Bindable var viewModel: ScanViewModel
    let group: DuplicateGroup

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
                        Text("Shortcuts: Space / ⌘Y Loupe · S / ⌘↩ Stage · K / ⌘K Skip · [ / ] Prev/Next · ⌘E Export")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()

                    if let firstCandidate = viewModel.primaryTriageCandidate(in: group) {
                        Button {
                            viewModel.loupeCandidate = firstCandidate
                        } label: {
                            Label("Loupe Compare", systemImage: "plus.magnifyingglass")
                        }
                    }

                    if stageableCount > 0 {
                        Button {
                            viewModel.triggerStageSelectedGroup()
                        } label: {
                            Text(
                                viewModel.sourceMode == .photosLibrary
                                    ? "Stage \(stageableCount) to \"\(PhotoAlbumStager.defaultAlbumTitle)\""
                                    : "Move \(stageableCount) to Trash"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isStaging)
                    } else if viewModel.isGroupFullyStaged(group) {
                        Label("Staged in Review Duplicates", systemImage: "checkmark.circle.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(EcosystemPalette.accent)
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
                            onCompare: { viewModel.loupeCandidate = asset }
                        )
                    }
                }
            }
            .padding(20)
        }
        .confirmationDialog(
            "Move \(stageableCount) duplicate \(stageableCount == 1 ? "file" : "files") in this group to Trash?",
            isPresented: $viewModel.confirmTrashSelectedGroup,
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

    private var isExcluded: Bool {
        !isKeeper && viewModel.isExcluded(asset)
    }

    private var isStaged: Bool {
        !isKeeper && viewModel.isStaged(asset)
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
                Text(asset.formatLabel)
                if asset.byteSize > 0 {
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))
                }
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
                Label("Corrupt or unreadable media — cannot be keeper", systemImage: "exclamationmark.octagon")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if !isKeeper {
                HStack(spacing: 8) {
                    Button("Set as Keeper") {
                        viewModel.setKeeper(asset, in: group)
                    }
                    .controlSize(.small)

                    Button("Compare") {
                        onCompare()
                    }
                    .controlSize(.small)

                    if !isProtectedNonKeeper && !isStaged {
                        Button(isExcluded ? "Include" : "Skip") {
                            viewModel.toggleExclusion(for: asset)
                        }
                        .controlSize(.small)
                    }

                    if asset.localFileURL != nil {
                        Spacer()
                        Button {
                            viewModel.revealInFinder(asset)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                        .help("Show in Finder")
                        .accessibilityLabel("Show \(asset.filename) in Finder")
                    }
                }
            } else {
                HStack {
                    Text("Locked as group keeper — stays untouched.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if asset.localFileURL != nil {
                        Spacer()
                        Button {
                            viewModel.revealInFinder(asset)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                        .help("Show in Finder")
                        .accessibilityLabel("Show \(asset.filename) in Finder")
                    }
                }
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
        .contextMenu {
            if !isKeeper && !asset.isCorrupt {
                Button("Set as Keeper") {
                    viewModel.setKeeper(asset, in: group)
                }
                Button("Compare with Keeper") {
                    onCompare()
                }
                if !isProtectedNonKeeper && !isStaged {
                    Button(isExcluded ? "Include in Staging" : "Skip Staging (Keep Both)") {
                        viewModel.toggleExclusion(for: asset)
                    }
                }
            }
            if asset.localFileURL != nil {
                Button("Show in Finder") {
                    viewModel.revealInFinder(asset)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(asset.filename), \(statusAccessibilityText), \(asset.pixelWidth) by \(asset.pixelHeight), \(asset.formatLabel)")
    }

    private var statusAccessibilityText: String {
        if isKeeper { return "Keeper" }
        if isStaged { return "Already staged" }
        if isProtectedNonKeeper { return "Protected" }
        if isExcluded { return "Skipped" }
        return viewModel.sourceMode == .photosLibrary ? "Candidate to stage" : "Candidate for Trash"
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
        } else if isStaged {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle")
                Text("Staged")
            }
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(EcosystemPalette.softTint)
            .foregroundStyle(EcosystemPalette.accent)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else if isProtectedNonKeeper {
            Text("Protected")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.15))
                .foregroundStyle(.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else if isExcluded {
            Text("Skipped")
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
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if contentMode == .fill {
                Rectangle()
                    .fill(Color.primary.opacity(0.05))
            }
            if let image {
                if contentMode == .fit {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                }
            } else if asset.isCorrupt {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task(id: "\(asset.id):\(pixelSize)") {
            image = await viewModel.thumbnail(for: asset, targetPixelSize: pixelSize)
        }
    }
}

// MARK: - Side-by-Side Synchronized Loupe Comparison Sheet

struct LoupeComparisonSheet: View {
    let viewModel: ScanViewModel
    let groupID: String
    let fallbackGroup: DuplicateGroup
    let initialCandidate: CandidateAsset

    @Environment(\.dismiss) private var dismiss
    @State private var activeCandidateID: String
    @State private var zoom: CGFloat = 1.0
    @State private var pinchStartZoom: CGFloat?
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero

    init(
        viewModel: ScanViewModel,
        groupID: String,
        fallbackGroup: DuplicateGroup,
        initialCandidate: CandidateAsset
    ) {
        self.viewModel = viewModel
        self.groupID = groupID
        self.fallbackGroup = fallbackGroup
        self.initialCandidate = initialCandidate
        self._activeCandidateID = State(initialValue: initialCandidate.id)
    }

    private var group: DuplicateGroup {
        viewModel.group(withID: groupID) ?? fallbackGroup
    }

    private var keeper: CandidateAsset {
        let kID = viewModel.activeKeeperID(for: group)
        return group.assets.first(where: { $0.id == kID }) ?? group.assets[0]
    }

    private var candidates: [CandidateAsset] {
        group.assets.filter { $0.id != keeper.id }
    }

    private var activeCandidate: CandidateAsset {
        candidates.first(where: { $0.id == activeCandidateID }) ?? candidates.first ?? initialCandidate
    }

    private var activeCandidateIndex: Int {
        candidates.firstIndex(where: { $0.id == activeCandidate.id }) ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("Side-by-Side Loupe")
                    .font(.headline.weight(.medium))

                if candidates.count > 1 {
                    Divider()
                        .frame(height: 18)
                    HStack(spacing: 6) {
                        Button {
                            let prev = (activeCandidateIndex - 1 + candidates.count) % candidates.count
                            activeCandidateID = candidates[prev].id
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .accessibilityLabel("Previous candidate")

                        Text("Candidate \(activeCandidateIndex + 1) of \(candidates.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button {
                            let next = (activeCandidateIndex + 1) % candidates.count
                            activeCandidateID = candidates[next].id
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .accessibilityLabel("Next candidate")
                    }
                }

                Divider()
                    .frame(height: 18)

                HStack(spacing: 8) {
                    Text("Zoom")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { zoom },
                            set: { newVal in
                                zoom = newVal
                                if newVal <= 1.01 {
                                    panOffset = .zero
                                    dragStartOffset = .zero
                                }
                            }
                        ),
                        in: 1.0...4.0,
                        step: 0.25
                    )
                    .frame(width: 130)
                    Text(String(format: "%.2f×", zoom))
                        .font(.caption.monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                    if zoom > 1.01 || panOffset != .zero {
                        Button("Reset") {
                            zoom = 1.0
                            panOffset = .zero
                            dragStartOffset = .zero
                        }
                        .controlSize(.small)
                    }
                }

                Spacer()

                if !activeCandidate.isCorrupt {
                    let isProtectedOrStaged = viewModel.isStaged(activeCandidate)
                        || activeCandidate.inProtectedAlbum
                        || (viewModel.protectFavorites && activeCandidate.isFavorite)
                    if !isProtectedOrStaged {
                        Button(viewModel.isExcluded(activeCandidate) ? "Include Candidate" : "Skip Candidate") {
                            viewModel.toggleExclusion(for: activeCandidate)
                        }
                        .keyboardShortcut("k", modifiers: [])
                    }

                    Button("Make \(activeCandidate.filename) Keeper") {
                        viewModel.setKeeper(activeCandidate, in: group)
                        dismiss()
                    }
                    .keyboardShortcut("m", modifiers: [])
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
                    onDrag: handleDrag,
                    onDragEnd: handleDragEnd,
                    onMagnify: handleMagnify,
                    onMagnifyEnd: handleMagnifyEnd
                )

                Divider()

                LoupePaneView(
                    viewModel: viewModel,
                    asset: activeCandidate,
                    roleLabel: "Candidate",
                    isKeeper: false,
                    zoom: zoom,
                    panOffset: panOffset,
                    onDrag: handleDrag,
                    onDragEnd: handleDragEnd,
                    onMagnify: handleMagnify,
                    onMagnifyEnd: handleMagnifyEnd
                )
            }
            .frame(minWidth: 920, minHeight: 540)
        }
        .tint(EcosystemPalette.accent)
        .onKeyPress(.space) {
            dismiss()
            return .handled
        }
    }

    private func handleDrag(_ translation: CGSize) {
        guard zoom > 1.01 else { return }
        panOffset = CGSize(
            width: dragStartOffset.width + translation.width,
            height: dragStartOffset.height + translation.height
        )
    }

    private func handleDragEnd() {
        dragStartOffset = panOffset
    }

    private func handleMagnify(_ magnification: CGFloat) {
        let base = pinchStartZoom ?? zoom
        if pinchStartZoom == nil {
            pinchStartZoom = zoom
        }
        let clamped = min(4.0, max(1.0, base * magnification))
        zoom = clamped
        if clamped <= 1.01 {
            panOffset = .zero
            dragStartOffset = .zero
        }
    }

    private func handleMagnifyEnd() {
        pinchStartZoom = nil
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
    let onMagnify: (CGFloat) -> Void
    let onMagnifyEnd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black.opacity(0.90)
                AssetThumbnailView(viewModel: viewModel, asset: asset, pixelSize: 1600, contentMode: .fit)
                    .padding(12)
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
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { val in onMagnify(val.magnification) }
                    .onEnded { _ in onMagnifyEnd() }
            )

            HStack {
                Text(roleLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isKeeper ? EcosystemPalette.accent : .orange)
                Text(asset.filename)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                Text(metadataText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var metadataText: String {
        let dims = "\(asset.pixelWidth)×\(asset.pixelHeight) · \(asset.formatLabel)"
        if asset.byteSize > 0 {
            return "\(dims) · \(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))"
        }
        return dims
    }
}
