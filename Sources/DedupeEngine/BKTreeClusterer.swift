import Accelerate
import Dispatch
import Foundation

public struct SignatureCluster: Sendable, Equatable {
    public let memberIDs: [String]
    public let similarityPercent: Int

    public init(memberIDs: [String], similarityPercent: Int) {
        self.memberIDs = memberIDs
        self.similarityPercent = similarityPercent
    }
}

/// Exact Pigeonhole Multi-Index Hashing (MIH) + Star-Pivot clusterer over 64-bit perceptual hashes
/// and L2-normalized Apple Vision feature prints.
/// Collapses identical hashes before indexing and uses contiguous CSR lookup tables parallelized across CPU cores
/// so 400,000+ item libraries cluster in seconds instead of degenerating like a 64-bit Hamming BK-tree.
public enum BKTreeClusterer {
    private struct UniqueHashKey: Hashable {
        let h0: UInt64
        let h1: UInt64
        let h2: UInt64
        let h3: UInt64
    }

    private struct UniqueNode {
        let h0: UInt64
        let h1: UInt64
        let h2: UInt64
        let h3: UInt64
        let rotCount: Int
        var memberIndices: [Int]
    }

    private struct BlockSpec {
        let shift: Int
        let width: Int
        let mask: UInt64
        var bucketCount: Int { 1 << width }
    }

    private struct FlatMIHTable {
        let spec: BlockSpec
        let offsets: [Int32]
        let nodeIndices: [Int32]
        let hashes: [UInt64]
    }

    private struct Edge {
        let u: Int32
        let v: Int32
        let sim: UInt8
    }

    public static func cluster(
        items: [(id: String, sig: ImageSignature)],
        algorithm: PerceptualAlgorithm,
        minSimilarityPercent: Int,
        matchRotations: Bool,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [SignatureCluster] {
        let clampedMinSim = max(1, min(100, minSimilarityPercent))
        let validItems: [(id: String, sig: ImageSignature)]
        if algorithm == .visionFeaturePrint {
            validItems = items.filter { !$0.sig.isCorrupt && !$0.sig.isSkippedICloud && !$0.sig.visionPrints.isEmpty }
        } else {
            validItems = items.filter { !$0.sig.isCorrupt && !$0.sig.isSkippedICloud }
        }
        guard validItems.count >= 2 else { return [] }

        if algorithm == .visionFeaturePrint {
            return clusterVision(
                items: validItems,
                minSimilarityPercent: clampedMinSim,
                matchRotations: matchRotations,
                isCancelled: isCancelled
            )
        }

        // Exact maximum Hamming distance whose rounded percentage >= clampedMinSim.
        var computedMaxDist = 0
        for d in 0...64 {
            let sim = Int(((64.0 - Double(d)) / 64.0 * 100.0).rounded())
            if sim >= clampedMinSim {
                computedMaxDist = d
            }
        }
        let maxDist = computedMaxDist

        // 1. Collapse identical signatures into unique nodes so thousands of solid/blank/identical images
        //    never materialize an O(M^2) adjacency clique.
        var nodeIndexByKey: [UniqueHashKey: Int] = [:]
        nodeIndexByKey.reserveCapacity(min(validItems.count, 131_072))
        var nodes: [UniqueNode] = []
        nodes.reserveCapacity(min(validItems.count, 131_072))

        for (idx, item) in validItems.enumerated() {
            let list: [UInt64]
            switch algorithm {
            case .pHash, .visionFeaturePrint: list = item.sig.pHashes
            case .dHash: list = item.sig.dHashes
            case .wHash: list = item.sig.wHashes
            }
            guard let h0 = list.first else { continue }
            let useRot = matchRotations && list.count > 1
            let h1 = useRot && list.count > 1 ? list[1] : 0
            let h2 = useRot && list.count > 2 ? list[2] : 0
            let h3 = useRot && list.count > 3 ? list[3] : 0
            let key = UniqueHashKey(h0: h0, h1: h1, h2: h2, h3: h3)

            if let existing = nodeIndexByKey[key] {
                nodes[existing].memberIndices.append(idx)
            } else {
                nodeIndexByKey[key] = nodes.count
                nodes.append(UniqueNode(
                    h0: h0,
                    h1: h1,
                    h2: h2,
                    h3: h3,
                    rotCount: useRot ? min(4, list.count) : 1,
                    memberIndices: [idx]
                ))
            }
        }

        let uniqueCount = nodes.count
        if uniqueCount == 0 { return [] }

        // Fast-path for 100% exact Hamming match (maxDist == 0).
        if maxDist == 0 {
            return clusterExactUniqueNodes(
                validItems: validItems,
                nodes: nodes,
                matchRotations: matchRotations
            )
        }

        // 2. Build contiguous CSR Pigeonhole Multi-Index Hashing tables over canonical h0 of each unique node.
        let (specs, maxBlockErrors) = selectPigeonholePartition(maxDist: maxDist)
        let tables: [FlatMIHTable] = specs.map { spec in
            buildFlatTable(nodes: nodes, spec: spec)
        }

        if isCancelled?() == true { return [] }

        // 3. Query all unique nodes in parallel across CPU cores.
        //    Proof of exact rotational symmetry:
        //    If d_sym(u, v) <= maxDist, then either min_r d(h_u^r, h_v^0) <= maxDist (found when worker processes u)
        //    or min_r d(h_v^r, h_u^0) <= maxDist (found when worker processes v).
        let workerCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let chunkSize = max(1, (uniqueCount + workerCount - 1) / workerCount)
        let actualChunks = max(1, (uniqueCount + chunkSize - 1) / chunkSize)
        final class EdgeBuckets: @unchecked Sendable {
            var buckets: [[Edge]]
            init(count: Int) { self.buckets = Array(repeating: [], count: count) }
        }
        final class ReadOnlyContext: @unchecked Sendable {
            let nodes: [UniqueNode]
            let tables: [FlatMIHTable]
            init(nodes: [UniqueNode], tables: [FlatMIHTable]) {
                self.nodes = nodes
                self.tables = tables
            }
        }
        let ctx = ReadOnlyContext(nodes: nodes, tables: tables)
        let edgeBuckets = EdgeBuckets(count: actualChunks)
        let maxNeighborsPerNode = 256

        DispatchQueue.concurrentPerform(iterations: actualChunks) { chunkIdx in
            let start = chunkIdx * chunkSize
            let end = min(uniqueCount, start + chunkSize)
            guard start < end else { return }

            var localEdges: [Edge] = []
            var seenStamp = [Int32](repeating: -1, count: uniqueCount)
            var foundNeighbors: [(Int, Int)] = []
            foundNeighbors.reserveCapacity(16)

            for u in start..<end {
                if (u & 0x3FF) == 0 && (isCancelled?() == true) {
                    return
                }
                let node = ctx.nodes[u]
                let stamp = Int32(u)
                foundNeighbors.removeAll(keepingCapacity: true)

                let rotCount = node.rotCount
                for rotIdx in 0..<rotCount {
                    let qHash: UInt64
                    switch rotIdx {
                    case 0: qHash = node.h0
                    case 1: qHash = node.h1
                    case 2: qHash = node.h2
                    default: qHash = node.h3
                    }

                    for table in ctx.tables {
                        let spec = table.spec
                        let baseBucket = Int((qHash >> spec.shift) & spec.mask)

                        // Probe 0-bit-flip exact block match
                        probeBucket(
                            bucket: baseBucket,
                            qHash: qHash,
                            selfIndex: u,
                            maxDist: maxDist,
                            stamp: stamp,
                            table: table,
                            seenStamp: &seenStamp,
                            foundNeighbors: &foundNeighbors,
                            limit: maxNeighborsPerNode
                        )

                        if maxBlockErrors >= 1 && foundNeighbors.count < maxNeighborsPerNode {
                            for bit in 0..<spec.width {
                                let flipped = baseBucket ^ (1 << bit)
                                probeBucket(
                                    bucket: flipped,
                                    qHash: qHash,
                                    selfIndex: u,
                                    maxDist: maxDist,
                                    stamp: stamp,
                                    table: table,
                                    seenStamp: &seenStamp,
                                    foundNeighbors: &foundNeighbors,
                                    limit: maxNeighborsPerNode
                                )
                                if foundNeighbors.count >= maxNeighborsPerNode { break }
                            }
                        }

                        if maxBlockErrors >= 2 && foundNeighbors.count < maxNeighborsPerNode {
                            outer: for b1 in 0..<spec.width {
                                let f1 = baseBucket ^ (1 << b1)
                                for b2 in (b1 + 1)..<spec.width {
                                    probeBucket(
                                        bucket: f1 ^ (1 << b2),
                                        qHash: qHash,
                                        selfIndex: u,
                                        maxDist: maxDist,
                                        stamp: stamp,
                                        table: table,
                                        seenStamp: &seenStamp,
                                        foundNeighbors: &foundNeighbors,
                                        limit: maxNeighborsPerNode
                                    )
                                    if foundNeighbors.count >= maxNeighborsPerNode { break outer }
                                }
                            }
                        }
                    }
                }

                for (v, bestDist) in foundNeighbors {
                    // Compute exact symmetric similarity between unique nodes u and v.
                    let vNode = ctx.nodes[v]
                    var symDist = bestDist
                    if matchRotations && vNode.rotCount > 1 {
                        let u0 = node.h0
                        let d1 = (u0 ^ vNode.h1).nonzeroBitCount
                        if d1 < symDist { symDist = d1 }
                        if vNode.rotCount > 2 {
                            let d2 = (u0 ^ vNode.h2).nonzeroBitCount
                            if d2 < symDist { symDist = d2 }
                        }
                        if vNode.rotCount > 3 {
                            let d3 = (u0 ^ vNode.h3).nonzeroBitCount
                            if d3 < symDist { symDist = d3 }
                        }
                    }
                    let sim = Int(((64.0 - Double(symDist)) / 64.0 * 100.0).rounded())
                    if sim >= clampedMinSim {
                        let lo = Int32(min(u, v))
                        let hi = Int32(max(u, v))
                        localEdges.append(Edge(u: lo, v: hi, sim: UInt8(sim)))
                    }
                }
            }

            edgeBuckets.buckets[chunkIdx] = localEdges
        }

        if isCancelled?() == true { return [] }

        // 4. Assemble sparse adjacency list over unique nodes only (typically very sparse even at 400k items).
        var adjacency: [[Int: Int]] = Array(repeating: [:], count: uniqueCount)
        for bucket in edgeBuckets.buckets {
            for edge in bucket {
                let u = Int(edge.u)
                let v = Int(edge.v)
                let sim = Int(edge.sim)
                if let prev = adjacency[u][v] {
                    if sim > prev {
                        adjacency[u][v] = sim
                        adjacency[v][u] = sim
                    }
                } else {
                    adjacency[u][v] = sim
                    adjacency[v][u] = sim
                }
            }
        }

        return partitionUniqueNodesIntoStarClusters(
            validItems: validItems,
            nodes: nodes,
            adjacency: adjacency
        )
    }

    @inline(__always)
    private static func probeBucket(
        bucket: Int,
        qHash: UInt64,
        selfIndex: Int,
        maxDist: Int,
        stamp: Int32,
        table: FlatMIHTable,
        seenStamp: inout [Int32],
        foundNeighbors: inout [(Int, Int)],
        limit: Int
    ) {
        let start = Int(table.offsets[bucket])
        let end = Int(table.offsets[bucket + 1])
        guard start < end else { return }

        for pos in start..<end {
            let d = (qHash ^ table.hashes[pos]).nonzeroBitCount
            if d <= maxDist {
                let v = Int(table.nodeIndices[pos])
                if v == selfIndex { continue }
                if seenStamp[v] != stamp {
                    seenStamp[v] = stamp
                    foundNeighbors.append((v, d))
                    if foundNeighbors.count >= limit { return }
                } else {
                    // Keep minimum distance if seen via another rotation/block
                    for k in 0..<foundNeighbors.count where foundNeighbors[k].0 == v {
                        if d < foundNeighbors[k].1 {
                            foundNeighbors[k].1 = d
                        }
                        break
                    }
                }
            }
        }
    }

    private static func selectPigeonholePartition(maxDist: Int) -> ([BlockSpec], Int) {
        if maxDist <= 3 {
            // 4 x 16-bit blocks, floor(3/4) = 0 errors in at least one block (4 lookups/query).
            return (makeUniformSpecs(widths: [16, 16, 16, 16]), 0)
        } else if maxDist <= 7 {
            // 4 x 16-bit blocks, floor(7/4) = 1 error in at least one block (68 lookups/query).
            return (makeUniformSpecs(widths: [16, 16, 16, 16]), 1)
        } else if maxDist <= 9 {
            // 5 blocks (13,13,13,13,12), floor(9/5) = 1 error in at least one block (69 lookups/query).
            return (makeUniformSpecs(widths: [13, 13, 13, 13, 12]), 1)
        } else if maxDist <= 11 {
            // 6 blocks (11,11,11,11,10,10), floor(11/6) = 1 error in at least one block.
            return (makeUniformSpecs(widths: [11, 11, 11, 11, 10, 10]), 1)
        } else {
            // 8 x 8-bit blocks with floor(maxDist/8) errors.
            return (makeUniformSpecs(widths: [8, 8, 8, 8, 8, 8, 8, 8]), min(2, maxDist / 8))
        }
    }

    private static func makeUniformSpecs(widths: [Int]) -> [BlockSpec] {
        var specs: [BlockSpec] = []
        var shift = 0
        for w in widths {
            let mask: UInt64 = (UInt64(1) << UInt64(w)) - 1
            specs.append(BlockSpec(shift: shift, width: w, mask: mask))
            shift += w
        }
        return specs
    }

    private static func buildFlatTable(nodes: [UniqueNode], spec: BlockSpec) -> FlatMIHTable {
        let bucketCount = spec.bucketCount
        let n = nodes.count
        var counts = [Int32](repeating: 0, count: bucketCount + 1)

        for u in 0..<n {
            let b = Int((nodes[u].h0 >> spec.shift) & spec.mask)
            counts[b + 1] += 1
        }
        for b in 1...bucketCount {
            counts[b] += counts[b - 1]
        }

        var writeCursor = counts
        var nodeIndices = [Int32](repeating: 0, count: n)
        var hashes = [UInt64](repeating: 0, count: n)

        for u in 0..<n {
            let h = nodes[u].h0
            let b = Int((h >> spec.shift) & spec.mask)
            let pos = Int(writeCursor[b])
            writeCursor[b] = Int32(pos + 1)
            nodeIndices[pos] = Int32(u)
            hashes[pos] = h
        }

        return FlatMIHTable(spec: spec, offsets: counts, nodeIndices: nodeIndices, hashes: hashes)
    }

    private static func clusterExactUniqueNodes(
        validItems: [(id: String, sig: ImageSignature)],
        nodes: [UniqueNode],
        matchRotations: Bool
    ) -> [SignatureCluster] {
        var byH0: [UInt64: [Int]] = [:]
        byH0.reserveCapacity(nodes.count)
        for (u, node) in nodes.enumerated() {
            byH0[node.h0, default: []].append(u)
        }

        var adjacency: [[Int: Int]] = Array(repeating: [:], count: nodes.count)
        for (u, node) in nodes.enumerated() {
            let rotList: [UInt64]
            if matchRotations && node.rotCount > 1 {
                rotList = [node.h0, node.h1, node.h2, node.h3].prefix(node.rotCount).map { $0 }
            } else {
                rotList = [node.h0]
            }
            for h in rotList {
                if let peers = byH0[h] {
                    for v in peers where v != u {
                        adjacency[u][v] = 100
                        adjacency[v][u] = 100
                    }
                }
            }
        }

        return partitionUniqueNodesIntoStarClusters(
            validItems: validItems,
            nodes: nodes,
            adjacency: adjacency
        )
    }

    /// Splits connected components of unique signature nodes using medoid/star pivots,
    /// then expands each unique node back to all underlying item IDs.
    private static func partitionUniqueNodesIntoStarClusters(
        validItems: [(id: String, sig: ImageSignature)],
        nodes: [UniqueNode],
        adjacency: [[Int: Int]]
    ) -> [SignatureCluster] {
        let n = nodes.count
        var visited = [Bool](repeating: false, count: n)
        var assigned = [Bool](repeating: false, count: n)
        var clusters: [SignatureCluster] = []

        // 1. Singleton unique nodes with 2+ identical items (e.g. 5,000 identical black images) emit directly in O(1).
        for u in 0..<n where adjacency[u].isEmpty && nodes[u].memberIndices.count >= 2 {
            assigned[u] = true
            visited[u] = true
            clusters.append(SignatureCluster(
                memberIDs: nodes[u].memberIndices.map { validItems[$0].id },
                similarityPercent: 100
            ))
        }

        // 2. Partition connected components with >= 2 unique nodes via star-pivot extraction.
        for start in 0..<n where !visited[start] && !adjacency[start].isEmpty {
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
                var ids: [String] = []
                ids.reserveCapacity(nodes[a].memberIndices.count + nodes[b].memberIndices.count)
                for idx in nodes[a].memberIndices { ids.append(validItems[idx].id) }
                for idx in nodes[b].memberIndices { ids.append(validItems[idx].id) }
                clusters.append(SignatureCluster(memberIDs: ids, similarityPercent: sim))
                continue
            }

            var remaining = component
            while !remaining.isEmpty {
                var bestPivot = -1
                var bestWeightDegree = -1
                var bestSimSum = -1

                for u in remaining {
                    var deg = 0
                    var simSum = 0
                    for (v, sim) in adjacency[u] where !assigned[v] {
                        deg += nodes[v].memberIndices.count
                        simSum += sim
                    }
                    if deg > bestWeightDegree || (deg == bestWeightDegree && simSum > bestSimSum) {
                        bestWeightDegree = deg
                        bestSimSum = simSum
                        bestPivot = u
                    }
                }

                guard bestPivot >= 0 else { break }

                if bestWeightDegree == 0 {
                    // Leftover isolated unique nodes inside component: emit any that have 2+ identical members.
                    for u in remaining where !assigned[u] {
                        assigned[u] = true
                        if nodes[u].memberIndices.count >= 2 {
                            clusters.append(SignatureCluster(
                                memberIDs: nodes[u].memberIndices.map { validItems[$0].id },
                                similarityPercent: 100
                            ))
                        }
                    }
                    break
                }

                assigned[bestPivot] = true
                var ids: [String] = nodes[bestPivot].memberIndices.map { validItems[$0].id }
                var minDirectSim = 100

                for (v, sim) in adjacency[bestPivot].sorted(by: { $0.key < $1.key }) where !assigned[v] {
                    assigned[v] = true
                    for idx in nodes[v].memberIndices {
                        ids.append(validItems[idx].id)
                    }
                    if sim < minDirectSim {
                        minDirectSim = sim
                    }
                }

                if ids.count >= 2 {
                    clusters.append(SignatureCluster(memberIDs: ids, similarityPercent: minDirectSim))
                }

                remaining.removeAll { assigned[$0] }
            }
        }

        return clusters.sorted { lhs, rhs in
            if lhs.similarityPercent != rhs.similarityPercent {
                return lhs.similarityPercent > rhs.similarityPercent
            }
            return (lhs.memberIDs.first ?? "") < (rhs.memberIDs.first ?? "")
        }
    }

    // MARK: - Apple Vision Clustering (Parallel Exact for <= 2,500, LSH-Accelerated for Large Libraries)

    private static func clusterVision(
        items: [(id: String, sig: ImageSignature)],
        minSimilarityPercent: Int,
        matchRotations: Bool,
        isCancelled: (@Sendable () -> Bool)?
    ) -> [SignatureCluster] {
        let n = items.count
        var nodes: [UniqueNode] = []
        nodes.reserveCapacity(n)
        for i in 0..<n {
            nodes.append(UniqueNode(h0: 0, h1: 0, h2: 0, h3: 0, rotCount: 1, memberIndices: [i]))
        }

        if n <= 2_500 {
            let workerCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
            let chunkSize = max(1, (n + workerCount - 1) / workerCount)
            let chunks = max(1, (n + chunkSize - 1) / chunkSize)
            final class PairBuckets: @unchecked Sendable {
                var buckets: [[Edge]]
                init(count: Int) { self.buckets = Array(repeating: [], count: count) }
            }
            final class ItemBox: @unchecked Sendable {
                let items: [(id: String, sig: ImageSignature)]
                init(_ items: [(id: String, sig: ImageSignature)]) { self.items = items }
            }
            let box = ItemBox(items)
            let pairBuckets = PairBuckets(count: chunks)

            DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
                let start = chunkIdx * chunkSize
                let end = min(n, start + chunkSize)
                var local: [Edge] = []
                for i in start..<end {
                    if (i & 0x3F) == 0 && (isCancelled?() == true) { return }
                    let sigI = box.items[i].sig
                    for j in (i + 1)..<n {
                        let sim = PerceptualHasher.similarityPercent(
                            sigI,
                            box.items[j].sig,
                            algorithm: .visionFeaturePrint,
                            matchRotations: matchRotations
                        )
                        if sim >= minSimilarityPercent {
                            local.append(Edge(u: Int32(i), v: Int32(j), sim: UInt8(sim)))
                        }
                    }
                }
                pairBuckets.buckets[chunkIdx] = local
            }

            if isCancelled?() == true { return [] }
            var adjacency: [[Int: Int]] = Array(repeating: [:], count: n)
            for b in pairBuckets.buckets {
                for e in b {
                    let u = Int(e.u)
                    let v = Int(e.v)
                    let sim = Int(e.sim)
                    adjacency[u][v] = sim
                    adjacency[v][u] = sim
                }
            }
            return partitionUniqueNodesIntoStarClusters(validItems: items, nodes: nodes, adjacency: adjacency)
        }

        // For large Vision libraries (> 2,500 items), project unit vectors into 64-bit SimHash signatures
        // and use exact MIH candidate generation before verifying exact vDSP cosine similarity.
        let simHashItems: [(id: String, sig: ImageSignature)] = items.map { item in
            let hashes = item.sig.visionPrints.map { simHash64(ofNormalizedVector: $0) }
            let synthetic = ImageSignature(pHashes: hashes, dHashes: [], wHashes: [], isCorrupt: false)
            return (item.id, synthetic)
        }
        // Cosine >= 0.85 corresponds to angle <= 31.8 deg (~18% bit flip rate -> allow ~82% SimHash recall pre-filter).
        let prefilterThreshold = max(82, minSimilarityPercent - 8)
        let candidateClusters = cluster(
            items: simHashItems,
            algorithm: .pHash,
            minSimilarityPercent: prefilterThreshold,
            matchRotations: matchRotations,
            isCancelled: isCancelled
        )
        let indexByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        var adjacency: [[Int: Int]] = Array(repeating: [:], count: n)
        for c in candidateClusters {
            let idxs = c.memberIDs.compactMap { indexByID[$0] }
            for a in 0..<idxs.count {
                let u = idxs[a]
                for b in (a + 1)..<idxs.count {
                    let v = idxs[b]
                    let sim = PerceptualHasher.similarityPercent(
                        items[u].sig,
                        items[v].sig,
                        algorithm: .visionFeaturePrint,
                        matchRotations: matchRotations
                    )
                    if sim >= minSimilarityPercent {
                        adjacency[u][v] = sim
                        adjacency[v][u] = sim
                    }
                }
            }
        }
        return partitionUniqueNodesIntoStarClusters(validItems: items, nodes: nodes, adjacency: adjacency)
    }

    private static func simHash64(ofNormalizedVector data: Data) -> UInt64 {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return 0 }
        var bits: UInt64 = 0
        data.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for b in 0..<64 {
                var acc: Float = 0
                var s = UInt64(b &+ 1) &* 0x9E37_79B9_7F4A_7C15
                // Sample 32 deterministic coordinates per hyperplane for fast Rademacher projection
                for _ in 0..<32 {
                    s &+= 0x9E37_79B9_7F4A_7C15
                    var z = s
                    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                    z ^= (z >> 31)
                    let idx = Int(z % UInt64(count))
                    let sign: Float = ((z >> 63) == 0) ? 1.0 : -1.0
                    acc += sign * floats[idx]
                }
                if acc > 0 {
                    bits |= (UInt64(1) << UInt64(b))
                }
            }
        }
        return bits
    }
}
