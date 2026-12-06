import Foundation

public struct SignatureCluster: Sendable, Equatable {
    public let memberIDs: [String]
    public let similarityPercent: Int

    public init(memberIDs: [String], similarityPercent: Int) {
        self.memberIDs = memberIDs
        self.similarityPercent = similarityPercent
    }
}

/// Metric BK-Tree + Union-Find clusterer over cached 64-bit perceptual hashes and Vision feature prints.
public enum BKTreeClusterer {
    private final class BKNode {
        let hash: UInt64
        var indices: [Int]
        var children: [Int: BKNode] = [:]

        init(hash: UInt64, index: Int) {
            self.hash = hash
            self.indices = [index]
        }
    }

    private struct DisjointSet {
        private var parent: [Int]
        private var bestSim: [Int]

        init(count: Int) {
            self.parent = Array(0..<count)
            self.bestSim = Array(repeating: 0, count: count)
        }

        mutating func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var curr = x
            while curr != root {
                let next = parent[curr]
                parent[curr] = root
                curr = next
            }
            return root
        }

        mutating func union(_ a: Int, _ b: Int, similarity: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra == rb {
                bestSim[ra] = max(bestSim[ra], similarity)
                return
            }
            parent[rb] = ra
            bestSim[ra] = max(max(bestSim[ra], bestSim[rb]), similarity)
        }

        mutating func groups() -> [(members: [Int], similarity: Int)] {
            var buckets: [Int: [Int]] = [:]
            for i in 0..<parent.count {
                let r = find(i)
                buckets[r, default: []].append(i)
            }
            return buckets.compactMap { root, members in
                guard members.count >= 2 else { return nil }
                return (members, bestSim[root])
            }
        }
    }

    public static func cluster(
        items: [(id: String, sig: ImageSignature)],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool
    ) -> [SignatureCluster] {
        let validItems = items.filter { !$0.sig.isCorrupt }
        guard validItems.count >= 2 else { return [] }

        if algorithm == .visionFeaturePrint && validItems.contains(where: { $0.sig.visionPrint != nil }) {
            return clusterPairwise(items: validItems, algorithm: algorithm, minSimilarityPercent: minSimilarityPercent, matchRotations: matchRotations)
        }

        // Maximum Hamming distance allowed for the target similarity percentage on a 64-bit hash.
        let maxDistance = Int(((100.0 - Double(minSimilarityPercent)) / 100.0 * 64.0).rounded(.down) + 0.0001)
        var dsu = DisjointSet(count: validItems.count)
        var rootNode: BKNode?

        func primaryHash(_ sig: ImageSignature) -> UInt64? {
            switch algorithm {
            case .pHash, .visionFeaturePrint: return sig.pHashes.first
            case .dHash: return sig.dHashes.first
            case .wHash: return sig.wHashes.first
            }
        }

        func rotationHashes(_ sig: ImageSignature) -> [UInt64] {
            let list: [UInt64]
            switch algorithm {
            case .pHash, .visionFeaturePrint: list = sig.pHashes
            case .dHash: list = sig.dHashes
            case .wHash: list = sig.wHashes
            }
            return matchRotations ? list : Array(list.prefix(1))
        }

        func insert(hash: UInt64, index: Int) {
            guard let root = rootNode else {
                rootNode = BKNode(hash: hash, index: index)
                return
            }
            var current = root
            while true {
                let dist = (current.hash ^ hash).nonzeroBitCount
                if dist == 0 {
                    current.indices.append(index)
                    return
                }
                if let child = current.children[dist] {
                    current = child
                } else {
                    current.children[dist] = BKNode(hash: hash, index: index)
                    return
                }
            }
        }

        func query(hash: UInt64, maxDist: Int) -> [(index: Int, distance: Int)] {
            guard let root = rootNode else { return [] }
            var stack = [root]
            var matches: [(Int, Int)] = []
            while let node = stack.popLast() {
                let dist = (node.hash ^ hash).nonzeroBitCount
                if dist <= maxDist {
                    for idx in node.indices {
                        matches.append((idx, dist))
                    }
                }
                let low = max(0, dist - maxDist)
                let high = dist + maxDist
                for (edgeDist, child) in node.children where edgeDist >= low && edgeDist <= high {
                    stack.append(child)
                }
            }
            return matches
        }

        // Query existing BK-tree with all dihedral candidates of item i, then insert item i's canonical 0-deg hash.
        for i in 0..<validItems.count {
            let sig = validItems[i].sig
            for rotHash in rotationHashes(sig) {
                for match in query(hash: rotHash, maxDist: maxDistance) where match.index != i {
                    let sim = Int(((64.0 - Double(match.distance)) / 64.0 * 100.0).rounded())
                    if sim >= minSimilarityPercent {
                        dsu.union(i, match.index, similarity: sim)
                    }
                }
            }
            if let canonical = primaryHash(sig) {
                insert(hash: canonical, index: i)
            }
        }

        return dsu.groups()
            .map { group in
                SignatureCluster(
                    memberIDs: group.members.map { validItems[$0].id },
                    similarityPercent: group.similarity
                )
            }
            .sorted { lhs, rhs in
                if lhs.similarityPercent != rhs.similarityPercent {
                    return lhs.similarityPercent > rhs.similarityPercent
                }
                return (lhs.memberIDs.first ?? "") < (rhs.memberIDs.first ?? "")
            }
    }

    private static func clusterPairwise(
        items: [(id: String, sig: ImageSignature)],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool
    ) -> [SignatureCluster] {
        var dsu = DisjointSet(count: items.count)
        for i in 0..<items.count {
            for j in (i + 1)..<items.count {
                let sim = PerceptualHasher.similarityPercent(items[i].sig, items[j].sig, algorithm: algorithm, matchRotations: matchRotations)
                if sim >= minSimilarityPercent {
                    dsu.union(i, j, similarity: sim)
                }
            }
        }
        return dsu.groups().map { group in
            SignatureCluster(
                memberIDs: group.members.map { items[$0].id },
                similarityPercent: group.similarity
            )
        }
    }
}
