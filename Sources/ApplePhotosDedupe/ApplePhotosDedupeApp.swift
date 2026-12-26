import AppKit
import AVFoundation
import AVKit
import DedupeEngine
import SwiftUI
import UniformTypeIdentifiers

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

    /// Vintage darkroom light-table archival surfaces (#f6f3eb ivory / #161513 darkroom charcoal).
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x16 / 255.0, green: 0x15 / 255.0, blue: 0x13 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xf6 / 255.0, green: 0xf3 / 255.0, blue: 0xeb / 255.0, alpha: 1.0)
    })

    static let cardSurface = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x1f / 255.0, green: 0x1d / 255.0, blue: 0x1a / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xfc / 255.0, green: 0xfa / 255.0, blue: 0xf5 / 255.0, alpha: 1.0)
    })

    static let filmWell = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x10 / 255.0, green: 0x0f / 255.0, blue: 0x0e / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xea / 255.0, green: 0xe4 / 255.0, blue: 0xd6 / 255.0, alpha: 1.0)
    })

    static let hairline = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0xf2 / 255.0, green: 0xee / 255.0, blue: 0xe6 / 255.0, alpha: 0.13)
            : NSColor(srgbRed: 0x1e / 255.0, green: 0x1c / 255.0, blue: 0x18 / 255.0, alpha: 0.14)
    })

    static let ochre = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0xea / 255.0, green: 0xb3 / 255.0, blue: 0x08 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x92 / 255.0, green: 0x40 / 255.0, blue: 0x0e / 255.0, alpha: 1.0)
    })

    static let ochreSoft = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0xea / 255.0, green: 0xb3 / 255.0, blue: 0x08 / 255.0, alpha: 0.15)
            : NSColor(srgbRed: 0x92 / 255.0, green: 0x40 / 255.0, blue: 0x0e / 255.0, alpha: 0.11)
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
            CommandGroup(replacing: .appInfo) {
                Button("About \(Self.windowTitle)") {
                    let credits = NSAttributedString(
                        string: "MIT License · Runs locally inside the macOS App Sandbox with zero data collection.\n\nIndependent open-source utility. Not affiliated with or endorsed by Apple Inc. Apple, Apple Photos, macOS, and iCloud are trademarks of Apple Inc.",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11),
                            .foregroundColor: NSColor.secondaryLabelColor,
                        ]
                    )
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .credits: credits,
                    ])
                }
            }

            CommandGroup(after: .saveItem) {
                Button("Export HTML Contact Sheet…") {
                    viewModel.exportReport(format: .html)
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(viewModel.groups.isEmpty || viewModel.isScanning || viewModel.isExporting || viewModel.isModalPanelOpen)

                Button("Export JSON Report…") {
                    viewModel.exportReport(format: .json)
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.groups.isEmpty || viewModel.isScanning || viewModel.isExporting || viewModel.isModalPanelOpen)

                Button("Export CSV Report…") {
                    viewModel.exportReport(format: .csv)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.groups.isEmpty || viewModel.isScanning || viewModel.isExporting || viewModel.isModalPanelOpen)

                Divider()

                Button("Clear Local Hash Cache…") {
                    Task { await viewModel.prepareClearCachePrompt() }
                }
                .disabled(viewModel.isScanning || viewModel.isStaging || viewModel.isModalPanelOpen)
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
                .disabled(viewModel.isModalPanelOpen || viewModel.visibleGroups.count < 2)

                Button("Next Duplicate Group") {
                    viewModel.selectNextGroup()
                }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(viewModel.isModalPanelOpen || viewModel.visibleGroups.count < 2)
            }

            CommandGroup(replacing: .help) {
                Button("Website & User Guide") {
                    if let url = URL(string: "https://cwmoriarty.com/apple-photos-dedupe/") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("Privacy Policy & Terms") {
                    if let url = URL(string: "https://cwmoriarty.com/apple-photos-dedupe/privacy.html") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Divider()
                Button("Copy Diagnostic Summary") {
                    viewModel.copyDiagnosticsToPasteboard()
                }
                Button("Report an Issue on GitHub") {
                    if let url = URL(string: "https://github.com/cwmoriarty/apple-photos-dedupe/issues") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}

struct MainWorkspaceView: View {
    @Bindable var viewModel: ScanViewModel
    @State private var confirmTrashAll = false
    @State private var isDropTargeted = false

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
                        Button("HTML Contact Sheet (.html)…") {
                            viewModel.exportReport(format: .html)
                        }
                        Divider()
                        Button("CSV Report (.csv)…") {
                            viewModel.exportReport(format: .csv)
                        }
                        Button("JSON Report (.json)…") {
                            viewModel.exportReport(format: .json)
                        }
                    } label: {
                        Label(
                            viewModel.isExporting ? "Exporting…" : "Export",
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .help("Export an archival HTML contact sheet, CSV, or JSON report")
                    .disabled(viewModel.isScanning || viewModel.isExporting)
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
        .confirmationDialog(
            "Clear local hash cache?",
            isPresented: $viewModel.confirmClearCache,
            titleVisibility: .visible
        ) {
            Button("Clear Cache", role: .destructive) {
                Task { await viewModel.clearLocalHashCache() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(viewModel.cacheStatsSummary)
        }
        .confirmationDialog(
            "Extract Apple Vision prints for \(viewModel.pendingVisionBackfillCount.formatted()) photos?",
            isPresented: $viewModel.confirmVisionBackfill,
            titleVisibility: .visible
        ) {
            Button("Extract Vision Prints") {
                viewModel.confirmStartVisionBackfill()
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelVisionBackfill()
            }
        } message: {
            Text("Apple Vision runs 4 neural inferences per photo (saved locally to SQLite cache for future scans). You can stop anytime.")
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(EcosystemPalette.accent, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = item as? URL
                }
                if let url {
                    Task { @MainActor in
                        viewModel.handleDroppedFolderURL(url)
                    }
                }
            }
            return true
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
              !viewModel.confirmClearCache,
              !viewModel.confirmVisionBackfill,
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
            guard viewModel.visibleGroups.count >= 2 else { return .ignored }
            viewModel.selectPreviousGroup()
            return .handled
        case "]":
            guard viewModel.visibleGroups.count >= 2 else { return .ignored }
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
                        .font(.system(.subheadline, design: .serif).weight(.medium))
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
                    Text("Engine")
                        .font(.system(.subheadline, design: .serif).weight(.medium))

                    Picker("Algorithm", selection: $viewModel.algorithm) {
                        ForEach(PerceptualAlgorithm.allCases, id: \.self) { algo in
                            Text(algo.rawValue).tag(algo)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Similarity")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(viewModel.similarity.rounded()))%")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(EcosystemPalette.accent)
                        }
                        Slider(value: $viewModel.similarity, in: 85...100, step: 1)
                    }

                    Toggle("Match 90°/180°/270°", isOn: $viewModel.matchRotations)
                        .font(.callout)
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Rules")
                        .font(.system(.subheadline, design: .serif).weight(.medium))

                    Toggle("Protect Favorites", isOn: $viewModel.protectFavorites)
                        .font(.callout)

                    if viewModel.sourceMode == .photosLibrary {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("iCloud downloads", isOn: $viewModel.allowICloudDownloads)
                                .font(.callout)
                                .help("Off by default so Optimize Mac Storage items stay in iCloud unless needed.")
                            if viewModel.needsICloudRescanHint {
                                Text("Run Scan Photos again to apply.")
                                    .font(.caption2)
                                    .foregroundStyle(EcosystemPalette.ochre)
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
        .background(EcosystemPalette.canvas)
    }
}

struct SummaryStatsCard: View {
    let viewModel: ScanViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Summary")
                .font(.system(.caption, design: .serif).weight(.medium))
                .foregroundStyle(.secondary)
            SummaryMetricRow(label: "Scanned", value: "\(viewModel.scannedAssetCount.formatted())")
            if let speed = viewModel.scanThroughputText {
                SummaryMetricRow(label: "Throughput", value: speed)
            }
            if viewModel.cacheHitCount > 0 {
                SummaryMetricRow(label: "Cache hits", value: "\(viewModel.cacheHitCount.formatted())")
            }
            if viewModel.skippedICloudCount > 0 {
                SummaryMetricRow(label: "iCloud skipped", value: "\(viewModel.skippedICloudCount.formatted())")
            }
            SummaryMetricRow(label: "Sheets", value: "\(viewModel.groups.count.formatted())")
            SummaryMetricRow(label: "To stage", value: "\(viewModel.totalStageableCount.formatted())")
            SummaryMetricRow(
                label: viewModel.isBackgroundEnriching ? "Reclaimable (updating…)" : "Reclaimable",
                value: viewModel.totalReclaimableBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: viewModel.totalReclaimableBytes, countStyle: .file)
                    : (viewModel.isBackgroundEnriching ? "Calculating…" : "0 bytes"),
                highlight: true
            )
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(EcosystemPalette.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(EcosystemPalette.hairline, lineWidth: 1)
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
                VStack(spacing: 8) {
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

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(GroupFilterMode.allCases) { mode in
                                let cnt = viewModel.count(for: mode)
                                if mode == .all || cnt > 0 {
                                    let active = viewModel.filterMode == mode
                                    Button {
                                        viewModel.filterMode = mode
                                    } label: {
                                        Text("\(mode.rawValue) \(cnt)")
                                            .font(.system(size: 11, design: .monospaced).weight(active ? .semibold : .regular))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(active ? EcosystemPalette.accent : EcosystemPalette.cardSurface)
                                            .foregroundStyle(active ? EcosystemPalette.onAccent : .secondary)
                                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(active ? EcosystemPalette.accent : EcosystemPalette.hairline, lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Search filename", text: $viewModel.searchQuery)
                            .textFieldStyle(.plain)
                            .font(.caption)
                        if !viewModel.searchQuery.isEmpty {
                            Button {
                                viewModel.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(EcosystemPalette.cardSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(EcosystemPalette.hairline, lineWidth: 1)
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(EcosystemPalette.canvas)
                Divider()
            }

            let rows = viewModel.visibleGroups
            if viewModel.groups.isEmpty {
                ContentUnavailableView(
                    viewModel.hasCompletedScan ? "No Duplicates Found" : "Contact Sheet",
                    systemImage: viewModel.hasCompletedScan ? "checkmark.circle" : "photo.on.rectangle.angled",
                    description: Text(
                        viewModel.hasCompletedScan
                            ? "Lower the similarity slider to inspect looser matches."
                            : "Run a scan to build contact sheets."
                    )
                )
            } else if rows.isEmpty {
                ContentUnavailableView(
                    "No Matching Sheets",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text(
                        viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Switch filter back to All to see all \(viewModel.groups.count) sheets."
                            : "No sheets match \"\(viewModel.searchQuery)\"."
                    )
                )
            } else {
                List(rows, selection: $viewModel.selectedGroupID) { group in
                    GroupListRowView(viewModel: viewModel, group: group)
                        .tag(group.id)
                }
                .scrollContentBackground(.hidden)
                .background(EcosystemPalette.canvas)
            }
        }
        .background(EcosystemPalette.canvas)
        .navigationTitle("Contact Sheets")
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
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(EcosystemPalette.hairline, lineWidth: 1)
                    )
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(String(format: "#%03d", viewModel.sheetNumber(for: group)))
                        .font(.system(size: 10, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(keeper?.filename ?? "Duplicate Sheet")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if fullyStaged {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(EcosystemPalette.accent)
                    }
                }
                HStack(spacing: 6) {
                    Text(group.matchTier == .exactSHA256 ? "EXACT" : "\(group.similarityPercent)%")
                        .font(.system(size: 11, design: .monospaced).weight(.medium))
                        .foregroundStyle(EcosystemPalette.accent)
                    Text("· \(group.assets.count) frames")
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
                    .font(.system(size: 11, design: .monospaced))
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
                        if let rateETA = viewModel.scanRateAndETAText {
                            Text(rateETA)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(EcosystemPalette.accent)
                        }
                        if progress.total > 0 {
                            Text("\(progress.completed.formatted()) / \(progress.total.formatted())")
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
                .background(EcosystemPalette.canvas)
                Divider()
            }

            if viewModel.isLimitedPhotosAccess && viewModel.sourceMode == .photosLibrary {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(EcosystemPalette.ochre)
                    Text("macOS granted Limited Photos access. Only selected items are visible to scans.")
                        .font(.callout)
                    Spacer()
                    Button("Open Privacy Settings") {
                        viewModel.openPhotosPrivacySettings()
                    }
                    .controlSize(.small)
                }
                .padding(12)
                .background(EcosystemPalette.ochreSoft)
                Divider()
            }

            if let status = viewModel.statusBanner {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(EcosystemPalette.accent)
                    Text(status)
                        .font(.callout)
                    Spacer()
                    if viewModel.canUndoLastStage {
                        Button("Undo") {
                            Task { await viewModel.undoLastStage() }
                        }
                        .controlSize(.small)
                    }
                    if viewModel.sourceMode == .photosLibrary && !viewModel.stagedAssetIDs.isEmpty {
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
        .background(EcosystemPalette.canvas)
    }
}

struct EmptyScanLandingView: View {
    let viewModel: ScanViewModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: viewModel.hasCompletedScan ? "checkmark.circle" : "photo.stack")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(EcosystemPalette.accent)

            Text(
                viewModel.hasCompletedScan
                    ? "Scan complete — no duplicates found"
                    : (viewModel.sourceMode == .photosLibrary ? "Archival Duplicate Light-Table" : "Local Folder Contact Sheet")
            )
            .font(.system(.title2, design: .serif).weight(.medium))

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
        .background(EcosystemPalette.canvas)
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

    private var activeKeeperAsset: CandidateAsset? {
        let kID = activeKeeperID
        return group.assets.first(where: { $0.id == kID }) ?? group.assets.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Sheet #\(String(format: "%03d", viewModel.sheetNumber(for: group))) · \(group.matchTier.rawValue) · \(group.similarityPercent)%")
                            .font(.system(.title3, design: .serif).weight(.medium))
                        Text("\(group.assets.count) frames · 1 keeper locked, \(stageableCount) eligible to stage")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Keys: Space / ⌘Y Loupe · S / ⌘↩ Stage · K / ⌘K Skip · [ / ] Sheet · ⌥⌘E HTML")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()

                    if let firstCandidate = viewModel.primaryTriageCandidate(in: group) {
                        Button {
                            viewModel.loupeCandidate = firstCandidate
                        } label: {
                            Label("Optical Loupe", systemImage: "plus.magnifyingglass")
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
                    ForEach(Array(group.assets.enumerated()), id: \.element.id) { index, asset in
                        AssetContactCardView(
                            viewModel: viewModel,
                            group: group,
                            asset: asset,
                            keeperAsset: activeKeeperAsset,
                            frameNumber: index + 1,
                            isKeeper: asset.id == activeKeeperID,
                            onCompare: { viewModel.loupeCandidate = asset }
                        )
                    }
                }
            }
            .padding(20)
        }
        .background(EcosystemPalette.canvas)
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
    let keeperAsset: CandidateAsset?
    let frameNumber: Int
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

    private static let frameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let date = asset.creationDate {
                    Text("\(String(format: "FRAME %02d", frameNumber)) · \(Self.frameDateFormatter.string(from: date))")
                        .font(.system(size: 10, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text(String(format: "FRAME %02d", frameNumber))
                        .font(.system(size: 10, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                statusBadge
            }

            AssetThumbnailView(viewModel: viewModel, asset: asset, pixelSize: 560)
                .aspectRatio(4.0 / 3.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(EcosystemPalette.hairline, lineWidth: 1)
                )

            Text(asset.filename)
                .font(.system(.caption, design: .monospaced).weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                Text("\(asset.pixelWidth)×\(asset.pixelHeight) (\(asset.megapixelsText))")
                Text("·")
                Text(asset.formatLabel)
                if asset.mediaKind == .video && asset.duration > 0 {
                    Text("·")
                    Text(Self.formatDuration(asset.duration))
                }
                if asset.byteSize > 0 {
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))
                }
                if asset.isFavorite {
                    Text("· Fav")
                }
                if asset.hasLocation {
                    Text("· GPS")
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)

            if !isKeeper, let keeper = keeperAsset, !asset.isCorrupt {
                Text(viewModel.decisionReason(keeper: keeper, over: asset))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if asset.isCorrupt {
                Label("Corrupt media — cannot be keeper", systemImage: "exclamationmark.octagon")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if !isKeeper {
                HStack(spacing: 8) {
                    Button("Set Keeper") {
                        viewModel.setKeeper(asset, in: group)
                    }
                    .controlSize(.small)

                    Button("Loupe") {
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
                    Text("Locked keeper — stays untouched.")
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
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(EcosystemPalette.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isKeeper ? EcosystemPalette.accent : EcosystemPalette.hairline,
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
            Text(viewModel.sourceMode == .photosLibrary ? "STAGE" : "TRASH")
                .font(.system(size: 10, design: .monospaced).weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(EcosystemPalette.ochreSoft)
                .foregroundStyle(EcosystemPalette.ochre)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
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

// MARK: - 4-Mode Precision Optical Loupe (Side-by-Side, Split Wipe, Blink Comparator, Diff Map)

enum LoupeInspectMode: String, CaseIterable, Identifiable {
    case sideBySide = "Side-by-Side"
    case splitWipe = "Split Wipe"
    case blink = "Blink"
    case diffMap = "Diff Map"

    var id: String { rawValue }
}

struct LoupeComparisonSheet: View {
    let viewModel: ScanViewModel
    let groupID: String
    let fallbackGroup: DuplicateGroup
    let initialCandidate: CandidateAsset

    @Environment(\.dismiss) private var dismiss
    @FocusState private var loupeFocused: Bool
    @State private var activeCandidateID: String
    @State private var inspectMode: LoupeInspectMode = .sideBySide
    @State private var splitPosition: CGFloat = 0.5
    @State private var blinkShowingCandidate = false
    @State private var showVideoPlayers = false
    @State private var keeperPlayer: AVPlayer?
    @State private var candidatePlayer: AVPlayer?
    @State private var diffImage: NSImage?
    @State private var isLoadingDiff = false
    @State private var sharpnessScores: (keeper: Double, candidate: Double)?
    @State private var keeperVideoFrames: [NSImage] = []
    @State private var candidateVideoFrames: [NSImage] = []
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
            HStack(spacing: 12) {
                Text("Optical Loupe")
                    .font(.system(.headline, design: .serif).weight(.medium))

                Picker("Mode", selection: $inspectMode) {
                    ForEach(LoupeInspectMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 310)

                if candidates.count > 1 {
                    Divider().frame(height: 18)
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

                        Text("\(activeCandidateIndex + 1)/\(candidates.count)")
                            .font(.system(.caption, design: .monospaced).monospacedDigit())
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

                Divider().frame(height: 18)

                HStack(spacing: 6) {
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
                        in: 1.0...6.0,
                        step: 0.25
                    )
                    .frame(width: 100)
                    Text(String(format: "%.2f×", zoom))
                        .font(.system(.caption, design: .monospaced).monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                    HStack(spacing: 2) {
                        ForEach([1.0, 2.0, 4.0], id: \.self) { preset in
                            Button("\(Int(preset))×") {
                                zoom = preset
                                if preset <= 1.01 {
                                    panOffset = .zero
                                    dragStartOffset = .zero
                                }
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                Spacer()

                if keeper.mediaKind == .video {
                    Button {
                        showVideoPlayers.toggle()
                    } label: {
                        Label(showVideoPlayers ? "Frames" : "Play Video", systemImage: showVideoPlayers ? "photo.on.rectangle" : "play.rectangle")
                    }
                    .controlSize(.small)
                }

                if !activeCandidate.isCorrupt {
                    let isProtectedOrStaged = viewModel.isStaged(activeCandidate)
                        || activeCandidate.inProtectedAlbum
                        || (viewModel.protectFavorites && activeCandidate.isFavorite)
                    if !isProtectedOrStaged {
                        Button(viewModel.isExcluded(activeCandidate) ? "Include" : "Skip") {
                            viewModel.toggleExclusion(for: activeCandidate)
                        }
                        .keyboardShortcut("k", modifiers: [])
                    }

                    Button("Make Keeper") {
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
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(EcosystemPalette.canvas)

            Divider()

            Group {
                if showVideoPlayers && keeper.mediaKind == .video {
                    HStack(spacing: 1) {
                        VStack(spacing: 0) {
                            if let kp = keeperPlayer {
                                VideoPlayer(player: kp)
                            } else {
                                ProgressView("Loading keeper video…")
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(Color.black.opacity(0.9))
                            }
                            HStack {
                                Text("KEEPER · \(keeper.filename)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(EcosystemPalette.accent)
                                Spacer()
                            }
                            .padding(10)
                            .background(EcosystemPalette.canvas)
                        }
                        Divider()
                        VStack(spacing: 0) {
                            if let cp = candidatePlayer {
                                VideoPlayer(player: cp)
                            } else {
                                ProgressView("Loading candidate video…")
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(Color.black.opacity(0.9))
                            }
                            HStack {
                                Text("CANDIDATE · \(activeCandidate.filename)")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(EcosystemPalette.ochre)
                                Spacer()
                            }
                            .padding(10)
                            .background(EcosystemPalette.canvas)
                        }
                    }
                } else {
                    switch inspectMode {
                    case .sideBySide:
                        HStack(spacing: 1) {
                            LoupePaneView(
                                viewModel: viewModel,
                                asset: keeper,
                                roleLabel: "KEEPER",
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
                                roleLabel: "CANDIDATE",
                                isKeeper: false,
                                zoom: zoom,
                                panOffset: panOffset,
                                onDrag: handleDrag,
                                onDragEnd: handleDragEnd,
                                onMagnify: handleMagnify,
                                onMagnifyEnd: handleMagnifyEnd
                            )
                        }
                    case .splitWipe:
                        SplitWipeStageView(
                            viewModel: viewModel,
                            keeper: keeper,
                            candidate: activeCandidate,
                            splitPosition: $splitPosition,
                            zoom: zoom,
                            panOffset: panOffset,
                            onDrag: handleDrag,
                            onDragEnd: handleDragEnd,
                            onMagnify: handleMagnify,
                            onMagnifyEnd: handleMagnifyEnd
                        )
                    case .blink:
                        VStack(spacing: 0) {
                            LoupePaneView(
                                viewModel: viewModel,
                                asset: blinkShowingCandidate ? activeCandidate : keeper,
                                roleLabel: blinkShowingCandidate ? "CANDIDATE (BLINK · PRESS B)" : "KEEPER (BLINK · PRESS B)",
                                isKeeper: !blinkShowingCandidate,
                                zoom: zoom,
                                panOffset: panOffset,
                                onDrag: handleDrag,
                                onDragEnd: handleDragEnd,
                                onMagnify: handleMagnify,
                                onMagnifyEnd: handleMagnifyEnd
                            )
                        }
                    case .diffMap:
                        ZStack {
                            Color(nsColor: NSColor(srgbRed: 0x16 / 255.0, green: 0x15 / 255.0, blue: 0x13 / 255.0, alpha: 1.0))
                            if let diffImage {
                                Image(nsImage: diffImage)
                                    .resizable()
                                    .scaledToFit()
                                    .padding(12)
                                    .scaleEffect(zoom)
                                    .offset(panOffset)
                            } else if isLoadingDiff {
                                ProgressView("Computing 4× pixel difference map…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Unable to render pixel difference for this media pair.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .gesture(
                            DragGesture()
                                .onChanged { val in handleDrag(val.translation) }
                                .onEnded { _ in handleDragEnd() }
                        )
                        .simultaneousGesture(
                            MagnifyGesture()
                                .onChanged { val in handleMagnify(val.magnification) }
                                .onEnded { _ in handleMagnifyEnd() }
                        )
                    }
                }
            }
            .frame(minWidth: 980, minHeight: 540)

            Divider()

            // Optical Spec Ledger & Video Keyframe Strip
            VStack(spacing: 8) {
                if keeper.mediaKind == .video && (!keeperVideoFrames.isEmpty || !candidateVideoFrames.isEmpty) {
                    HStack(spacing: 16) {
                        HStack(spacing: 4) {
                            Text("KEEPER 15/50/85%")
                                .font(.system(size: 10, design: .monospaced).weight(.semibold))
                                .foregroundStyle(EcosystemPalette.accent)
                            ForEach(Array(keeperVideoFrames.enumerated()), id: \.offset) { _, frame in
                                Image(nsImage: frame)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 48, height: 32)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            Text("CANDIDATE 15/50/85%")
                                .font(.system(size: 10, design: .monospaced).weight(.semibold))
                                .foregroundStyle(EcosystemPalette.ochre)
                            ForEach(Array(candidateVideoFrames.enumerated()), id: \.offset) { _, frame in
                                Image(nsImage: frame)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 48, height: 32)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                    }
                }

                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Text("DECISION:")
                            .font(.system(size: 11, design: .monospaced).weight(.semibold))
                            .foregroundStyle(EcosystemPalette.accent)
                        Text(viewModel.decisionReason(keeper: keeper, over: activeCandidate))
                            .font(.system(size: 11, design: .monospaced))
                    }
                    if let s = sharpnessScores, s.keeper > 1, s.candidate > 1 {
                        let ratio = ((s.keeper - s.candidate) / max(1, min(s.keeper, s.candidate))) * 100.0
                        let focusText: String = {
                            if abs(ratio) < 3.0 { return "Focus: equal" }
                            if ratio > 0 { return String(format: "Focus: Keeper +%.0f%% sharper", ratio) }
                            return String(format: "Focus: Candidate +%.0f%% sharper", -ratio)
                        }()
                        Text("· \(focusText)")
                            .font(.system(size: 11, design: .monospaced).weight(.medium))
                            .foregroundStyle(ratio >= -3.0 ? EcosystemPalette.accent : EcosystemPalette.ochre)
                    }
                    if keeper.byteSize > 0 && activeCandidate.byteSize > 0 {
                        let saved = ByteCountFormatter.string(fromByteCount: activeCandidate.byteSize, countStyle: .file)
                        Text("· Reclaims \(saved)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if inspectMode == .blink {
                        Button(blinkShowingCandidate ? "Show Keeper (B)" : "Show Candidate (B)") {
                            blinkShowingCandidate.toggle()
                        }
                        .controlSize(.small)
                    } else if inspectMode == .splitWipe {
                        HStack(spacing: 6) {
                            Text("Wipe")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Slider(value: $splitPosition, in: 0.05...0.95)
                                .frame(width: 120)
                        }
                    } else if inspectMode == .diffMap {
                        Text("Dark = identical · Gold = compression · Crimson = edit")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text("1–4 Modes · B Blink · K Skip · M Keeper · Esc Close")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(EcosystemPalette.canvas)
        }
        .tint(EcosystemPalette.accent)
        .focusable()
        .focusEffectDisabled()
        .focused($loupeFocused)
        .onAppear {
            loupeFocused = true
        }
        .onDisappear {
            keeperPlayer?.pause()
            candidatePlayer?.pause()
            keeperPlayer = nil
            candidatePlayer = nil
        }
        .task(id: "\(showVideoPlayers):\(keeper.id):\(activeCandidate.id)") {
            keeperPlayer?.pause()
            candidatePlayer?.pause()
            guard showVideoPlayers && keeper.mediaKind == .video else {
                keeperPlayer = nil
                candidatePlayer = nil
                return
            }
            async let kItem = viewModel.videoPlayerItem(for: keeper)
            async let cItem = viewModel.videoPlayerItem(for: activeCandidate)
            if let ki = await kItem { keeperPlayer = AVPlayer(playerItem: ki) }
            if let ci = await cItem { candidatePlayer = AVPlayer(playerItem: ci) }
        }
        .task(id: "\(keeper.id):\(activeCandidate.id)") {
            sharpnessScores = await viewModel.loupeSharpness(keeper: keeper, candidate: activeCandidate)
            if keeper.mediaKind == .video {
                async let kFrames = viewModel.videoPreviewFrames(for: keeper)
                async let cFrames = viewModel.videoPreviewFrames(for: activeCandidate)
                keeperVideoFrames = await kFrames
                candidateVideoFrames = await cFrames
            } else {
                keeperVideoFrames = []
                candidateVideoFrames = []
            }
        }
        .task(id: "\(inspectMode.rawValue):\(keeper.id):\(activeCandidate.id)") {
            guard inspectMode == .diffMap else { return }
            isLoadingDiff = true
            diffImage = await viewModel.differenceImage(keeper: keeper, candidate: activeCandidate)
            isLoadingDiff = false
        }
        .onKeyPress { press in
            guard press.modifiers.isEmpty else { return .ignored }
            if press.key == .space {
                dismiss()
                return .handled
            }
            switch press.characters.lowercased() {
            case "1": showVideoPlayers = false; inspectMode = .sideBySide; return .handled
            case "2": showVideoPlayers = false; inspectMode = .splitWipe; return .handled
            case "3": showVideoPlayers = false; inspectMode = .blink; return .handled
            case "4", "d": showVideoPlayers = false; inspectMode = .diffMap; return .handled
            case "p":
                if keeper.mediaKind == .video {
                    showVideoPlayers.toggle()
                    return .handled
                }
                return .ignored
            case "+", "=":
                zoom = min(6.0, zoom + 0.5)
                return .handled
            case "-":
                zoom = max(1.0, zoom - 0.5)
                if zoom <= 1.01 { panOffset = .zero; dragStartOffset = .zero }
                return .handled
            case "0":
                zoom = 1.0
                panOffset = .zero
                dragStartOffset = .zero
                return .handled
            case "b":
                showVideoPlayers = false
                if inspectMode != .blink {
                    inspectMode = .blink
                    blinkShowingCandidate = true
                } else {
                    blinkShowingCandidate.toggle()
                }
                return .handled
            default:
                return .ignored
            }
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
        let clamped = min(6.0, max(1.0, base * magnification))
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

struct SplitWipeStageView: View {
    let viewModel: ScanViewModel
    let keeper: CandidateAsset
    let candidate: CandidateAsset
    @Binding var splitPosition: CGFloat
    let zoom: CGFloat
    let panOffset: CGSize
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void
    let onMagnify: (CGFloat) -> Void
    let onMagnifyEnd: () -> Void
    @State private var isDraggingCurtain: Bool?

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let splitX = width * splitPosition

            ZStack {
                Color(nsColor: NSColor(srgbRed: 0x10 / 255.0, green: 0x0f / 255.0, blue: 0x0e / 255.0, alpha: 1.0))

                // Right side (full frame underneath): Candidate
                AssetThumbnailView(viewModel: viewModel, asset: candidate, pixelSize: 1600, contentMode: .fit)
                    .padding(12)
                    .scaleEffect(zoom)
                    .offset(panOffset)

                // Left side (masked to splitX): Keeper
                AssetThumbnailView(viewModel: viewModel, asset: keeper, pixelSize: 1600, contentMode: .fit)
                    .padding(12)
                    .scaleEffect(zoom)
                    .offset(panOffset)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: splitX)
                    }

                // Vertical optical curtain hairline & brass/green thumb
                Rectangle()
                    .fill(EcosystemPalette.accent)
                    .frame(width: 2)
                    .position(x: splitX, y: geo.size.height / 2)

                Circle()
                    .fill(EcosystemPalette.accent)
                    .frame(width: 24, height: 24)
                    .overlay(
                        Image(systemName: "arrow.left.and.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(EcosystemPalette.onAccent)
                    )
                    .position(x: splitX, y: geo.size.height / 2)

                // Engraved corner labels
                HStack {
                    Text("KEEPER · \(keeper.filename)")
                        .font(.system(size: 11, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.68))
                        .foregroundStyle(EcosystemPalette.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Spacer()
                    Text("CANDIDATE · \(candidate.filename)")
                        .font(.system(size: 11, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.68))
                        .foregroundStyle(EcosystemPalette.ochre)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .padding(12)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        if isDraggingCurtain == nil {
                            let nearCurtain = abs(val.startLocation.x - splitX) <= 36
                            isDraggingCurtain = (zoom <= 1.01) || nearCurtain
                        }
                        if isDraggingCurtain == true {
                            splitPosition = min(0.95, max(0.05, val.location.x / width))
                        } else {
                            onDrag(val.translation)
                        }
                    }
                    .onEnded { _ in
                        if isDraggingCurtain == false {
                            onDragEnd()
                        }
                        isDraggingCurtain = nil
                    }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { val in onMagnify(val.magnification) }
                    .onEnded { _ in onMagnifyEnd() }
            )
        }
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
                    .foregroundStyle(isKeeper ? EcosystemPalette.accent : EcosystemPalette.ochre)
                Text(asset.filename)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                Text(metadataText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(EcosystemPalette.canvas)
        }
    }

    private var metadataText: String {
        var parts = ["\(asset.pixelWidth)×\(asset.pixelHeight)", asset.formatLabel]
        if asset.mediaKind == .video && asset.duration > 0 {
            let total = max(0, Int(asset.duration.rounded()))
            parts.append(String(format: "%d:%02d", total / 60, total % 60))
        }
        if asset.byteSize > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: asset.byteSize, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}
