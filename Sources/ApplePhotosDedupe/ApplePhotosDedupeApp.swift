import SwiftUI
import DedupeEngine

@main
struct ApplePhotosDedupeApp: App {
    var body: some Scene {
        WindowGroup("ApplePhotosDedupe") {
            RootView()
                .frame(minWidth: 920, minHeight: 620)
        }
    }
}

struct RootView: View {
    @State private var algorithm: PerceptualAlgorithm = .pHash
    @State private var similarity: Double = 95

    private let accentGreen = Color(red: 0x2d / 255.0, green: 0x6a / 255.0, blue: 0x4f / 255.0)

    var body: some View {
        NavigationSplitView {
            Form {
                Picker("Algorithm", selection: $algorithm) {
                    ForEach(PerceptualAlgorithm.allCases, id: \.self) { algo in
                        Text(algo.rawValue).tag(algo)
                    }
                }
                LabeledContent("Similarity") {
                    Text("\(Int(similarity))%")
                        .monospacedDigit()
                }
                Slider(value: $similarity, in: 85...100, step: 1)
            }
            .padding(16)
            .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 300)
        } detail: {
            ContentUnavailableView(
                "Ready to scan Apple Photos",
                systemImage: "photo.stack",
                description: Text("Finds duplicate photos and videos and stages candidates into the \"\(PhotoAlbumStager.defaultAlbumTitle)\" album.")
            )
        }
        .tint(accentGreen)
    }
}
