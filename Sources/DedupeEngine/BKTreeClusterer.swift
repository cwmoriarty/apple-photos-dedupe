import Foundation

public struct SignatureCluster: Sendable, Equatable {
    public let memberIDs: [String]
    public let similarityPercent: Int

    public init(memberIDs: [String], similarityPercent: Int) {
        self.memberIDs = memberIDs
        self.similarityPercent = similarityPercent
    }
}

/// Metric BK-Tree + Star-Pivot clusterer over cached 64-bit perceptual hashes and Vision feature prints.
/// Prevents single-linkage burst chaining so every member in a cluster directly meets minSimilarityPercent to the cluster pivot.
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

    public static func cluster(
        items: [(id: String, sig: ImageSignature)],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool
    ) -> [SignatureCluster] {
        let validItems: [(id: String, sig: ImageSignature)]
        if algorithm == .visionFeaturePrint {
            validItems = items.filter { !$0.sig.isCorrupt && !$0.sig.isSkippedICloud && !$0.sig.visionPrints.isEmpty }
        } else {
            validItems = items.filter { !$0.sig.isCorrupt && !$0.sig.isSkippedICloud }
        }
        guard validItems.count >= 2 else { return [] }

        if algorithm == .visionFeaturePrint {
            return clusterPairwise(
                items: validItems,
                algorithm: algorithm,
                minSimilarityPercent: minSimilarityPercent,
                matchRotations: matchRotations
            )
        }

        // Pad BK-tree search radius by 2 bits when matchRotations is on so symmetric reverse-rotation pairs are never missed,
        // then filter every candidate pair through exact symmetric similarityPercent.
        let baseMaxDist = Int(((100.0 - Double(minSimilarityPercent)) / 100.0 * 64.0).rounded(.down) + 0.0001)
        let queryRadius = matchRotations ? min(64, baseMaxDist + 2) : baseMaxDist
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

        func query(hash: UInt64, maxDist: Int) -> [Int] {
            guard let root = rootNode else { return [] }
            var stack = [root]
            var matches: [Int] = []
            while let node = stack.popLast() {
                let dist = (node.hash ^ hash).nonzeroBitCount
                if dist <= maxDist {
                    matches.append(contentsOf: node.indices)
                }
                let low = max(0, dist - maxDist)
                let high = dist + maxDist
                for (edgeDist, child) in node.children where edgeDist >= low && edgeDist <= high {
                    stack.append(child)
                }
            }
            return matches
        }

        var adjacency: [[Int: Int]] = Array(repeating: [:], count: validItems.count)

        for i in 0..<validItems.count {
            let sig = validItems[i].sig
            var candidateNeighbors = Set<Int>()
            for rotHash in rotationHashes(sig) {
                for idx in query(hash: rotHash, maxDist: queryRadius) where idx != i {
                    candidateNeighbors.insert(idx)
                }
            }
            for j in candidateNeighbors {
                let sim = PerceptualHasher.similarityPercent(
                    sig,
                    validItems[j].sig,
                    algorithm: algorithm,
                    matchRotations: matchRotations
                )
                if sim >= minSimilarityPercent {
                    adjacency[i][j] = sim
                    adjacency[j][i] = sim
                }
            }
            if let canonical = primaryHash(sig) {
                insert(hash: canonical, index: i)
            }
        }

        return partitionAdjacencyIntoStarClusters(items: validItems, adjacency: adjacency)
    }

    private static func clusterPairwise(
        items: [(id: String, sig: ImageSignature)],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool
    ) -> [SignatureCluster] {
        var adjacency: [[Int: Int]] = Array(repeating: [:], count: items.count)
        for i in 0..<items.count {
            for j in (i + 1)..<items.count {
                let sim = PerceptualHasher.similarityPercent(
                    items[i].sig,
                    items[j].sig,
                    algorithm: algorithm,
                    matchRotations: matchRotations
                )
                if sim >= minSimilarityPercent {
                    adjacency[i][j] = sim
                    adjacency[j][i] = sim
                }
            }
        }
        return partitionAdjacencyIntoStarClusters(items: items, adjacency: adjacency)
    }

    /// Splits connected components using medoid/star pivots so transitive chains cannot collapse distinct burst shots into one group.
    private static func partitionAdjacencyIntoStarClusters(
        items: [(id: String, sig: ImageSignature)],
        adjacency: [[Int: Int]]
    ) -> [SignatureCluster] {
        let n = items.count
        var visited = [Bool](repeating: false, count: n)
        var assigned = [Bool](repeating: false, count: n)
        var clusters: [SignatureCluster] = []

        for start in 0..<n where !visited[start] && !adjacency[start].isEmpty {
            // Collect connected component
            var component: [Int] = []
            var queue: [Int] = [start]
            visited[start] = true
            var head = 0
            while head < queue.count {
                let u = queue[head]
                head += 1
                component.append(u)
                for v in adjacency[u].keys where !visited[v] {
                    visited[v] = true
                    queue.append(v)
                }
            }

            if component.count == 2 {
                let a = component[0]
                let b = component[1]
                let sim = adjacency[a][b] ?? 100
                assigned[a] = true
                assigned[b] = true
                clusters.append(SignatureCluster(
                    memberIDs: [items[a].id, items[b].id],
                    similarityPercent: sim
                ))
                continue
            }

            // Star-pivot greedy extraction within the component
            while true {
                let remaining = component.filter { !assigned[$0] }
                guard remaining.count >= 2 else { break }

                var bestPivot = -1
                var bestDegree = 0
                var bestSimSum = -1

                for u in remaining {
                    var deg = 0
                    var simSum = 0
                    for (v, sim) in adjacency[u] where !assigned[v] {
                        deg += 1
                        simSum += sim
                    }
                    if deg > bestDegree || (deg == bestDegree && simSum > bestSimSum) {
                        bestDegree = deg
                        bestSimSum = simSum
                        bestPivot = u
                    }
                }

                guard bestPivot >= 0, bestDegree >= 1 else { break }

                var members = [bestPivot]
                var minDirectSim = 100
                assigned[bestPivot] = true

                for (v, sim) in adjacency[bestPivot].sorted(by: { $0.key < $1.key }) where !assigned[v] {
                    assigned[v] = true
                    members.append(v)
                    if sim < minDirectSim {
                        minDirectSim = sim
                    }
                }

                if members.count >= 2 {
                    clusters.append(SignatureCluster(
                        memberIDs: members.map { items[$0].id },
                        similarityPercent: minDirectSim
                    ))
                }
            }
        }

        return clusters.sorted { lhs, rhs in
            if lhs.similarityPercent != rhs.similarityPercent {
                return lhs.similarityPercent > rhs.similarityPercent
            }
            return (lhs.memberIDs.first ?? "") < (rhs.memberIDs.first ?? "")
        }
    }
}
