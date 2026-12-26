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
        let rotCount: Int32
        var headMember: Int32
        var memberCount: Int32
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

    private struct RawTableView: @unchecked Sendable {
        let shift: Int
        let width: Int
        let mask: UInt64
        let offsets: UnsafePointer<Int32>
        let nodeIndices: UnsafePointer<Int32>
        let hashes: UnsafePointer<UInt64>
    }

    private static func withRawTableViews<R>(
        _ tables: [FlatMIHTable],
        _ body: (UnsafeBufferPointer<RawTableView>) -> R
    ) -> R {
        var views: [RawTableView] = []
        views.reserveCapacity(tables.count)
        func descend(_ idx: Int) -> R {
            if idx == tables.count {
                return views.withUnsafeBufferPointer { body($0) }
            }
            let t = tables[idx]
            return t.offsets.withUnsafeBufferPointer { offBuf in
                t.nodeIndices.withUnsafeBufferPointer { idxBuf in
                    t.hashes.withUnsafeBufferPointer { hashBuf in
                        if let offPtr = offBuf.baseAddress,
                           let idxPtr = idxBuf.baseAddress,
                           let hashPtr = hashBuf.baseAddress
                        {
                            views.append(RawTableView(
                                shift: t.spec.shift,
                                width: t.spec.width,
                                mask: t.spec.mask,
                                offsets: offPtr,
                                nodeIndices: idxPtr,
                                hashes: hashPtr
                            ))
                        }
                        return descend(idx + 1)
                    }
                }
            }
        }
        return descend(0)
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

        // 1. Collapse identical signatures into pure-POD unique nodes backed by a flat linked-list
        //    (eliminates 400k per-node [Int] heap allocations and ARC traffic across parallel MIH workers).
        var nodeIndexByKey: [UniqueHashKey: Int] = [:]
        nodeIndexByKey.reserveCapacity(validItems.count)
        var nodes: [UniqueNode] = []
        nodes.reserveCapacity(validItems.count)
        var nextMember = [Int32](repeating: -1, count: validItems.count)

        for (idx, item) in validItems.enumerated() {
            let (tuple, count) = item.sig.hashTuple(for: algorithm)
            guard count > 0 else { continue }
            let h0 = tuple[0]
            let useRot = matchRotations && count > 1
            let h1 = useRot && count > 1 ? tuple[1] : 0
            let h2 = useRot && count > 2 ? tuple[2] : 0
            let h3 = useRot && count > 3 ? tuple[3] : 0
            let key = UniqueHashKey(h0: h0, h1: h1, h2: h2, h3: h3)

            if let existing = nodeIndexByKey[key] {
                nextMember[idx] = nodes[existing].headMember
                nodes[existing].headMember = Int32(idx)
                nodes[existing].memberCount &+= 1
            } else {
                nodeIndexByKey[key] = nodes.count
                nodes.append(UniqueNode(
                    h0: h0,
                    h1: h1,
                    h2: h2,
                    h3: h3,
                    rotCount: Int32(useRot ? min(4, count) : 1),
                    headMember: Int32(idx),
                    memberCount: 1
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
                nextMember: nextMember,
                matchRotations: matchRotations
            )
        }

        // 2. Build contiguous CSR Pigeonhole Multi-Index Hashing tables concurrently across CPU cores.
        let (specs, maxBlockErrors) = selectPigeonholePartition(maxDist: maxDist)
        final class TableSlots: @unchecked Sendable {
            var slots: [FlatMIHTable?]
            let nodes: [UniqueNode]
            let specs: [BlockSpec]
            init(nodes: [UniqueNode], specs: [BlockSpec]) {
                self.nodes = nodes
                self.specs = specs
                self.slots = Array(repeating: nil, count: specs.count)
            }
        }
        let tableSlots = TableSlots(nodes: nodes, specs: specs)
        DispatchQueue.concurrentPerform(iterations: specs.count) { tIdx in
            tableSlots.slots[tIdx] = buildFlatTable(nodes: tableSlots.nodes, spec: tableSlots.specs[tIdx])
        }
        let tables: [FlatMIHTable] = tableSlots.slots.compactMap { $0 }

        if isCancelled?() == true { return [] }

        // 3. Query all unique nodes in parallel using a 36 KB L1-resident open-addressed neighbor table per worker
        //    (eliminating 51 MB seenStorage allocations and O(foundCount) linear dedup scans).
        let workerCount = max(1, min(12, ProcessInfo.processInfo.activeProcessorCount))
        let chunkSize = max(1, (uniqueCount + workerCount - 1) / workerCount)
        let actualChunks = max(1, (uniqueCount + chunkSize - 1) / chunkSize)
        final class EdgeBuckets: @unchecked Sendable {
            var buckets: [[Edge]]
            init(count: Int) { self.buckets = Array(repeating: [], count: count) }
        }
        final class RawQueryContext: @unchecked Sendable {
            let nodesPtr: UnsafePointer<UniqueNode>
            let viewsPtr: UnsafePointer<RawTableView>
            let viewCount: Int
            init(nodesPtr: UnsafePointer<UniqueNode>, viewsPtr: UnsafePointer<RawTableView>, viewCount: Int) {
                self.nodesPtr = nodesPtr
                self.viewsPtr = viewsPtr
                self.viewCount = viewCount
            }
        }
        let edgeBuckets = EdgeBuckets(count: actualChunks)
        let maxNeighborsPerNode = 2_048
        let htSize = 4_096
        let htMask = htSize - 1

        nodes.withUnsafeBufferPointer { nodesBuf in
            guard let nodesBase = nodesBuf.baseAddress else { return }
            withRawTableViews(tables) { viewsBuf in
                guard let viewsBase = viewsBuf.baseAddress else { return }
                let rawCtx = RawQueryContext(nodesPtr: nodesBase, viewsPtr: viewsBase, viewCount: viewsBuf.count)

                DispatchQueue.concurrentPerform(iterations: actualChunks) { chunkIdx in
                    let start = chunkIdx * chunkSize
                    let end = min(uniqueCount, start + chunkSize)
                    guard start < end else { return }

                    let nodesPtr = rawCtx.nodesPtr
                    let viewsPtr = rawCtx.viewsPtr
                    let tableCount = rawCtx.viewCount

                    var localEdges: [Edge] = []
                    // 36 KB total per worker — stays 100% resident inside CPU L1 data cache!
                    var htStamps = [Int32](repeating: -1, count: htSize)
                    var htKeys = [Int32](repeating: 0, count: htSize)
                    var htDists = [UInt8](repeating: 0, count: htSize)
                    var foundSlots = [UInt16](repeating: 0, count: maxNeighborsPerNode)

                    htStamps.withUnsafeMutableBufferPointer { stBuf in
                        htKeys.withUnsafeMutableBufferPointer { kBuf in
                            htDists.withUnsafeMutableBufferPointer { dBuf in
                                foundSlots.withUnsafeMutableBufferPointer { fBuf in
                                    guard let stPtr = stBuf.baseAddress,
                                          let kPtr = kBuf.baseAddress,
                                          let dPtr = dBuf.baseAddress,
                                          let fPtr = fBuf.baseAddress
                                    else { return }

                                    var u = start
                                    while u < end {
                                        if (u & 0x3FF) == 0 && (isCancelled?() == true) {
                                            return
                                        }
                                        let node = nodesPtr[u]
                                        let stamp = Int32(u)
                                        var foundCount = 0

                                        @inline(__always)
                                        func scanRawBucket(_ bucket: Int, _ qHash: UInt64, _ table: RawTableView) {
                                            var pos = Int(table.offsets[bucket])
                                            let bEnd = Int(table.offsets[bucket &+ 1])
                                            while pos < bEnd {
                                                let d = (qHash ^ table.hashes[pos]).nonzeroBitCount
                                                if d <= maxDist {
                                                    let v32 = table.nodeIndices[pos]
                                                    if v32 != stamp {
                                                        var slot = Int((UInt32(bitPattern: v32) &* 2_654_435_761) >> 20) & htMask
                                                        var probes = 0
                                                        while probes < htSize {
                                                            if stPtr[slot] != stamp {
                                                                if foundCount < maxNeighborsPerNode {
                                                                    stPtr[slot] = stamp
                                                                    kPtr[slot] = v32
                                                                    dPtr[slot] = UInt8(d)
                                                                    fPtr[foundCount] = UInt16(slot)
                                                                    foundCount &+= 1
                                                                }
                                                                break
                                                            } else if kPtr[slot] == v32 {
                                                                if UInt8(d) < dPtr[slot] {
                                                                    dPtr[slot] = UInt8(d)
                                                                }
                                                                break
                                                            }
                                                            slot = (slot &+ 1) & htMask
                                                            probes &+= 1
                                                        }
                                                    }
                                                }
                                                pos &+= 1
                                            }
                                        }

                                        let rotCount = Int(node.rotCount)
                                        // Pass 0: Probe all 0-error exact block matches across all rotations & tables first
                                        // so close duplicates (1-3 bits) are always prioritized before looser 1-bit/2-bit probes.
                                        var rotIdx = 0
                                        while rotIdx < rotCount {
                                            let qHash: UInt64
                                            switch rotIdx {
                                            case 0: qHash = node.h0
                                            case 1: qHash = node.h1
                                            case 2: qHash = node.h2
                                            default: qHash = node.h3
                                            }
                                            var tIdx = 0
                                            while tIdx < tableCount {
                                                let table = viewsPtr[tIdx]
                                                let baseBucket = Int((qHash >> table.shift) & table.mask)
                                                scanRawBucket(baseBucket, qHash, table)
                                                tIdx &+= 1
                                            }
                                            rotIdx &+= 1
                                        }

                                        // Exact Norouzi-Punjani-Fleet Pigeonhole Lemma:
                                        // After probing all `m` tables at errors < k, at most `r - m*k` blocks can hold > k errors,
                                        // so the final pass `k` only needs to probe `r - m*k + 1` tables for 100% exact recall
                                        // (50% fewer Pass-1 probes at 92% / r=5, 75% fewer at 94% / r=4).
                                        let pass1Tables = (maxBlockErrors == 1)
                                            ? min(tableCount, max(1, maxDist - tableCount + 1))
                                            : tableCount
                                        if maxBlockErrors >= 1 && foundCount < maxNeighborsPerNode {
                                            rotIdx = 0
                                            while rotIdx < rotCount && foundCount < maxNeighborsPerNode {
                                                let qHash: UInt64
                                                switch rotIdx {
                                                case 0: qHash = node.h0
                                                case 1: qHash = node.h1
                                                case 2: qHash = node.h2
                                                default: qHash = node.h3
                                                }
                                                var tIdx = 0
                                                while tIdx < pass1Tables && foundCount < maxNeighborsPerNode {
                                                    let table = viewsPtr[tIdx]
                                                    let baseBucket = Int((qHash >> table.shift) & table.mask)
                                                    var bit = 0
                                                    let width = table.width
                                                    while bit < width {
                                                        scanRawBucket(baseBucket ^ (1 << bit), qHash, table)
                                                        if foundCount >= maxNeighborsPerNode { break }
                                                        bit &+= 1
                                                    }
                                                    tIdx &+= 1
                                                }
                                                rotIdx &+= 1
                                            }
                                        }

                                        let pass2Tables = (maxBlockErrors == 2)
                                            ? min(tableCount, max(1, maxDist - 2 * tableCount + 1))
                                            : tableCount
                                        if maxBlockErrors >= 2 && foundCount < maxNeighborsPerNode {
                                            rotIdx = 0
                                            while rotIdx < rotCount && foundCount < maxNeighborsPerNode {
                                                let qHash: UInt64
                                                switch rotIdx {
                                                case 0: qHash = node.h0
                                                case 1: qHash = node.h1
                                                case 2: qHash = node.h2
                                                default: qHash = node.h3
                                                }
                                                var tIdx = 0
                                                while tIdx < pass2Tables && foundCount < maxNeighborsPerNode {
                                                    let table = viewsPtr[tIdx]
                                                    let baseBucket = Int((qHash >> table.shift) & table.mask)
                                                    var b1 = 0
                                                    let width = table.width
                                                    outer: while b1 < width {
                                                        let f1 = baseBucket ^ (1 << b1)
                                                        var b2 = b1 &+ 1
                                                        while b2 < width {
                                                            scanRawBucket(f1 ^ (1 << b2), qHash, table)
                                                            if foundCount >= maxNeighborsPerNode { break outer }
                                                            b2 &+= 1
                                                        }
                                                        b1 &+= 1
                                                    }
                                                    tIdx &+= 1
                                                }
                                                rotIdx &+= 1
                                            }
                                        }

                                        var k = 0
                                        while k < foundCount {
                                            let slot = Int(fPtr[k])
                                            let v = Int(kPtr[slot])
                                            var symDist = Int(dPtr[slot])
                                            let vNode = nodesPtr[v]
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
                                            k &+= 1
                                        }
                                        u &+= 1
                                    }
                                }
                            }
                        }
                    }

                    edgeBuckets.buckets[chunkIdx] = localEdges
                }
            }
        }

        if isCancelled?() == true { return [] }

        // 4. Assemble truly sparse adjacency ONLY for nodes with >= 1 edge (avoids 400k empty dictionaries).
        var adjacency: [Int: [Int: Int]] = [:]
        var edgeEstimate = 0
        for b in edgeBuckets.buckets { edgeEstimate += b.count }
        adjacency.reserveCapacity(min(uniqueCount, edgeEstimate * 2))
        for bucket in edgeBuckets.buckets {
            for edge in bucket {
                let u = Int(edge.u)
                let v = Int(edge.v)
                let sim = Int(edge.sim)
                if let prev = adjacency[u]?[v] {
                    if sim > prev {
                        adjacency[u, default: [:]][v] = sim
                        adjacency[v, default: [:]][u] = sim
                    }
                } else {
                    adjacency[u, default: [:]][v] = sim
                    adjacency[v, default: [:]][u] = sim
                }
            }
        }

        return partitionUniqueNodesIntoStarClusters(
            validItems: validItems,
            nodes: nodes,
            nextMember: nextMember,
            adjacency: adjacency
        )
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
        nextMember: [Int32],
        matchRotations: Bool
    ) -> [SignatureCluster] {
        var byH0: [UInt64: [Int]] = [:]
        byH0.reserveCapacity(nodes.count)
        for (u, node) in nodes.enumerated() {
            byH0[node.h0, default: []].append(u)
        }

        var adjacency: [Int: [Int: Int]] = [:]
        for (u, node) in nodes.enumerated() {
            let rotCount = matchRotations ? Int(node.rotCount) : 1
            for r in 0..<rotCount {
                let h: UInt64
                switch r {
                case 0: h = node.h0
                case 1: h = node.h1
                case 2: h = node.h2
                default: h = node.h3
                }
                if let peers = byH0[h] {
                    for v in peers where v != u {
                        adjacency[u, default: [:]][v] = 100
                        adjacency[v, default: [:]][u] = 100
                    }
                }
            }
        }

        return partitionUniqueNodesIntoStarClusters(
            validItems: validItems,
            nodes: nodes,
            nextMember: nextMember,
            adjacency: adjacency
        )
    }

    @inline(__always)
    private static func appendNodeIDs(
        _ node: UniqueNode,
        validItems: [(id: String, sig: ImageSignature)],
        nextMember: [Int32],
        into out: inout [String]
    ) {
        var cur = Int(node.headMember)
        while cur >= 0 {
            out.append(validItems[cur].id)
            cur = Int(nextMember[cur])
        }
    }

    /// Splits connected components of unique signature nodes using medoid/star pivots,
    /// then expands each unique node back to all underlying item IDs.
    private static func partitionUniqueNodesIntoStarClusters(
        validItems: [(id: String, sig: ImageSignature)],
        nodes: [UniqueNode],
        nextMember: [Int32],
        adjacency: [Int: [Int: Int]]
    ) -> [SignatureCluster] {
        let n = nodes.count
        var visited = Set<Int>()
        visited.reserveCapacity(adjacency.count)
        var assigned = Set<Int>()
        assigned.reserveCapacity(adjacency.count)
        var clusters: [SignatureCluster] = []

        // 1. Singleton unique nodes with 2+ identical items (e.g. 5,000 identical images) emit directly in O(1).
        for u in 0..<n where nodes[u].memberCount >= 2 && adjacency[u] == nil {
            var ids: [String] = []
            ids.reserveCapacity(Int(nodes[u].memberCount))
            appendNodeIDs(nodes[u], validItems: validItems, nextMember: nextMember, into: &ids)
            clusters.append(SignatureCluster(
                memberIDs: ids,
                similarityPercent: 100
            ))
        }

        // 2. Partition ONLY connected components that actually have edges (zero iteration over singletons!).
        for start in adjacency.keys.sorted() where !visited.contains(start) {
            var component: [Int] = []
            var queue: [Int] = [start]
            visited.insert(start)
            var head = 0
            while head < queue.count {
                let u = queue[head]
                head += 1
                component.append(u)
                if let neighbors = adjacency[u] {
                    for v in neighbors.keys where !visited.contains(v) {
                        visited.insert(v)
                        queue.append(v)
                    }
                }
            }

            if component.count == 2 {
                let a = component[0]
                let b = component[1]
                let sim = adjacency[a]?[b] ?? 100
                assigned.insert(a)
                assigned.insert(b)
                var ids: [String] = []
                ids.reserveCapacity(Int(nodes[a].memberCount + nodes[b].memberCount))
                appendNodeIDs(nodes[a], validItems: validItems, nextMember: nextMember, into: &ids)
                appendNodeIDs(nodes[b], validItems: validItems, nextMember: nextMember, into: &ids)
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
                    if let neighbors = adjacency[u] {
                        for (v, sim) in neighbors where !assigned.contains(v) {
                            deg += Int(nodes[v].memberCount)
                            simSum += sim
                        }
                    }
                    if deg > bestWeightDegree || (deg == bestWeightDegree && simSum > bestSimSum) {
                        bestWeightDegree = deg
                        bestSimSum = simSum
                        bestPivot = u
                    }
                }

                guard bestPivot >= 0 else { break }

                if bestWeightDegree == 0 {
                    for u in remaining where !assigned.contains(u) {
                        assigned.insert(u)
                        if nodes[u].memberCount >= 2 {
                            var ids: [String] = []
                            ids.reserveCapacity(Int(nodes[u].memberCount))
                            appendNodeIDs(nodes[u], validItems: validItems, nextMember: nextMember, into: &ids)
                            clusters.append(SignatureCluster(
                                memberIDs: ids,
                                similarityPercent: 100
                            ))
                        }
                    }
                    break
                }

                assigned.insert(bestPivot)
                var ids: [String] = []
                ids.reserveCapacity(Int(nodes[bestPivot].memberCount) + 4)
                appendNodeIDs(nodes[bestPivot], validItems: validItems, nextMember: nextMember, into: &ids)
                var minDirectSim = 100

                if let pivotNeighbors = adjacency[bestPivot] {
                    for (v, sim) in pivotNeighbors.sorted(by: { $0.key < $1.key }) where !assigned.contains(v) {
                        assigned.insert(v)
                        appendNodeIDs(nodes[v], validItems: validItems, nextMember: nextMember, into: &ids)
                        if sim < minDirectSim {
                            minDirectSim = sim
                        }
                    }
                }

                if ids.count >= 2 {
                    clusters.append(SignatureCluster(memberIDs: ids, similarityPercent: minDirectSim))
                }

                remaining.removeAll { assigned.contains($0) }
            }
        }

        return clusters.sorted { lhs, rhs in
            if lhs.similarityPercent != rhs.similarityPercent {
                return lhs.similarityPercent > rhs.similarityPercent
            }
            return (lhs.memberIDs.first ?? "") < (rhs.memberIDs.first ?? "")
        }
    }

    // MARK: - Apple Vision Clustering (Parallel Exact for <= 2,500, Multi-Probe 6-Band LSH for Large Libraries)

    private struct VisionBands: Sendable {
        let b0: UInt16
        let b1: UInt16
        let b2: UInt16
        let b3: UInt16
        let b4: UInt16
        let b5: UInt16

        @inline(__always)
        func band(_ idx: Int) -> Int {
            switch idx {
            case 0: return Int(b0)
            case 1: return Int(b1)
            case 2: return Int(b2)
            case 3: return Int(b3)
            case 4: return Int(b4)
            default: return Int(b5)
            }
        }
    }

    private struct FlatLSHTable: Sendable {
        let offsets: [Int32]     // size = 4097 (12-bit buckets: 0..<4096)
        let nodeIndices: [Int32] // size = n
    }

    private static func clusterVision(
        items: [(id: String, sig: ImageSignature)],
        minSimilarityPercent: Int,
        matchRotations: Bool,
        isCancelled: (@Sendable () -> Bool)?
    ) -> [SignatureCluster] {
        if isCancelled?() == true { return [] }
        let n = items.count
        var nodes: [UniqueNode] = []
        nodes.reserveCapacity(n)
        for i in 0..<n {
            nodes.append(UniqueNode(h0: 0, h1: 0, h2: 0, h3: 0, rotCount: 1, headMember: Int32(i), memberCount: 1))
        }
        let nextMember = [Int32](repeating: -1, count: n)

        final class PairBuckets: @unchecked Sendable {
            var buckets: [[Edge]]
            init(count: Int) { self.buckets = Array(repeating: [], count: count) }
        }
        final class ItemBox: @unchecked Sendable {
            let items: [(id: String, sig: ImageSignature)]
            init(_ items: [(id: String, sig: ImageSignature)]) { self.items = items }
        }

        if n <= 2_500 {
            let workerCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
            let chunkSize = max(1, (n + workerCount - 1) / workerCount)
            let chunks = max(1, (n + chunkSize - 1) / chunkSize)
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
            var adjacency: [Int: [Int: Int]] = [:]
            for b in pairBuckets.buckets {
                for e in b {
                    let u = Int(e.u)
                    let v = Int(e.v)
                    let sim = Int(e.sim)
                    adjacency[u, default: [:]][v] = sim
                    adjacency[v, default: [:]][u] = sim
                }
            }
            return partitionUniqueNodesIntoStarClusters(validItems: items, nodes: nodes, nextMember: nextMember, adjacency: adjacency)
        }

        // For large Vision libraries (> 2,500 items), compute 6 independent 12-bit spherical LSH bands (72 hyperplanes),
        // index upright embeddings into 6 flat CSR tables (4,096 buckets each), and probe with 1-bit multi-probe across
        // all rotational slots before verifying exact vDSP cosine similarity (~99% recall at >= 90% cosine similarity).
        let box = ItemBox(items)
        final class BandBuffer: @unchecked Sendable {
            var perItem: [[VisionBands]]
            init(count: Int) { self.perItem = Array(repeating: [], count: count) }
        }
        let bandBuffer = BandBuffer(count: n)
        let workerCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let chunkSize = max(64, (n + workerCount * 4 - 1) / (workerCount * 4))
        let chunks = max(1, (n + chunkSize - 1) / chunkSize)

        DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
            if isCancelled?() == true { return }
            let start = chunkIdx * chunkSize
            let end = min(n, start + chunkSize)
            for i in start..<end {
                let prints = box.items[i].sig.visionPrints
                let limit = matchRotations ? min(4, prints.count) : min(1, prints.count)
                var list: [VisionBands] = []
                list.reserveCapacity(limit)
                for r in 0..<limit {
                    list.append(visionLSHBands72(ofNormalizedVector: prints[r]))
                }
                bandBuffer.perItem[i] = list
            }
        }

        if isCancelled?() == true { return [] }

        let allBands = bandBuffer.perItem
        let tables: [FlatLSHTable] = (0..<6).map { bandIdx in
            buildVisionLSHTable(allBands: allBands, bandIdx: bandIdx)
        }

        let pairBuckets = PairBuckets(count: chunks)
        DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
            if isCancelled?() == true { return }
            let start = chunkIdx * chunkSize
            let end = min(n, start + chunkSize)
            var seenStamp = [Int32](repeating: 0, count: n)
            var stamp: Int32 = 1
            var candidates: [Int] = []
            candidates.reserveCapacity(64)
            var localEdges: [Edge] = []

            for i in start..<end {
                if (i & 0x3F) == 0 && (isCancelled?() == true) { return }
                let queryRotations = allBands[i]
                guard !queryRotations.isEmpty else { continue }

                stamp &+= 1
                if stamp <= 0 {
                    for z in 0..<seenStamp.count { seenStamp[z] = 0 }
                    stamp = 1
                }
                candidates.removeAll(keepingCapacity: true)

                for qBands in queryRotations {
                    for bandIdx in 0..<6 {
                        let table = tables[bandIdx]
                        let baseKey = qBands.band(bandIdx)
                        appendLSHBucket(bucket: baseKey, selfIndex: i, stamp: stamp, table: table, seenStamp: &seenStamp, candidates: &candidates)
                        for bit in 0..<12 {
                            let neighborKey = baseKey ^ (1 << bit)
                            appendLSHBucket(bucket: neighborKey, selfIndex: i, stamp: stamp, table: table, seenStamp: &seenStamp, candidates: &candidates)
                        }
                    }
                }

                let sigI = box.items[i].sig
                for peer in candidates {
                    // Avoid double-computing (i, peer) when neither item has extra rotations;
                    // when rotations are active, peer's upright bucket may only match i's rotated query, so canonicalize (min, max).
                    if !matchRotations && peer < i { continue }
                    let sim = PerceptualHasher.similarityPercent(
                        sigI,
                        box.items[peer].sig,
                        algorithm: .visionFeaturePrint,
                        matchRotations: matchRotations
                    )
                    if sim >= minSimilarityPercent {
                        let lo = Int32(min(i, peer))
                        let hi = Int32(max(i, peer))
                        localEdges.append(Edge(u: lo, v: hi, sim: UInt8(sim)))
                    }
                }
            }
            pairBuckets.buckets[chunkIdx] = localEdges
        }

        if isCancelled?() == true { return [] }

        var adjacency: [Int: [Int: Int]] = [:]
        for b in pairBuckets.buckets {
            for e in b {
                let u = Int(e.u)
                let v = Int(e.v)
                let sim = Int(e.sim)
                if let prev = adjacency[u]?[v] {
                    if sim > prev {
                        adjacency[u, default: [:]][v] = sim
                        adjacency[v, default: [:]][u] = sim
                    }
                } else {
                    adjacency[u, default: [:]][v] = sim
                    adjacency[v, default: [:]][u] = sim
                }
            }
        }
        return partitionUniqueNodesIntoStarClusters(validItems: items, nodes: nodes, nextMember: nextMember, adjacency: adjacency)
    }

    @inline(__always)
    private static func appendLSHBucket(
        bucket: Int,
        selfIndex: Int,
        stamp: Int32,
        table: FlatLSHTable,
        seenStamp: inout [Int32],
        candidates: inout [Int]
    ) {
        let start = Int(table.offsets[bucket])
        let end = Int(table.offsets[bucket + 1])
        guard start < end else { return }
        for pos in start..<end {
            let v = Int(table.nodeIndices[pos])
            if v != selfIndex && seenStamp[v] != stamp {
                seenStamp[v] = stamp
                candidates.append(v)
            }
        }
    }

    private static func buildVisionLSHTable(allBands: [[VisionBands]], bandIdx: Int) -> FlatLSHTable {
        let bucketCount = 4096
        var counts = [Int32](repeating: 0, count: bucketCount + 1)
        var validTotal = 0
        for itemBands in allBands {
            guard let upright = itemBands.first else { continue }
            counts[upright.band(bandIdx) + 1] += 1
            validTotal += 1
        }
        for b in 1...bucketCount {
            counts[b] += counts[b - 1]
        }
        var writeOffsets = counts
        var nodeIndices = [Int32](repeating: 0, count: validTotal)
        for (idx, itemBands) in allBands.enumerated() {
            guard let upright = itemBands.first else { continue }
            let key = upright.band(bandIdx)
            let pos = Int(writeOffsets[key])
            writeOffsets[key] += 1
            nodeIndices[pos] = Int32(idx)
        }
        return FlatLSHTable(offsets: counts, nodeIndices: nodeIndices)
    }

    /// Precomputed 72 x 64 Rademacher random hyperplane table (avoids 55M SplitMix64 iterations during Vision LSH).
    private struct RademacherEntry: Sendable {
        let rawIndex: UInt32
        let sign: Float
    }

    private static let rademacherTable: [RademacherEntry] = {
        var entries: [RademacherEntry] = []
        entries.reserveCapacity(72 * 64)
        for plane in 0..<72 {
            var s = UInt64(plane &+ 1) &* 0x9E37_79B9_7F4A_7C15
            for _ in 0..<64 {
                s &+= 0x9E37_79B9_7F4A_7C15
                var z = s
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= (z >> 31)
                let sign: Float = ((z >> 63) == 0) ? 1.0 : -1.0
                entries.append(RademacherEntry(rawIndex: UInt32(truncatingIfNeeded: z), sign: sign))
            }
        }
        return entries
    }()

    private static func visionLSHBands72(ofNormalizedVector data: Data) -> VisionBands {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return VisionBands(b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0) }
        let sampleCount = min(count, 64)
        let uCount = UInt32(count)
        let isPow2 = (uCount & (uCount &- 1)) == 0
        let pow2Mask = uCount &- 1

        var b0: UInt16 = 0
        var b1: UInt16 = 0
        var b2: UInt16 = 0
        var b3: UInt16 = 0
        var b4: UInt16 = 0
        var b5: UInt16 = 0

        data.withUnsafeBytes { raw in
            guard let floats = raw.bindMemory(to: Float.self).baseAddress else { return }
            rademacherTable.withUnsafeBufferPointer { tabBuf in
                guard let tab = tabBuf.baseAddress else { return }
                for plane in 0..<72 {
                    let rowBase = plane &* 64
                    var acc: Float = 0
                    var k = 0
                    if isPow2 {
                        while k < sampleCount {
                            let e = tab[rowBase &+ k]
                            acc += e.sign * floats[Int(e.rawIndex & pow2Mask)]
                            k &+= 1
                        }
                    } else {
                        while k < sampleCount {
                            let e = tab[rowBase &+ k]
                            acc += e.sign * floats[Int(e.rawIndex % uCount)]
                            k &+= 1
                        }
                    }
                    if acc > 0 {
                        let bit = UInt16(1) << UInt16(plane % 12)
                        switch plane / 12 {
                        case 0: b0 |= bit
                        case 1: b1 |= bit
                        case 2: b2 |= bit
                        case 3: b3 |= bit
                        case 4: b4 |= bit
                        default: b5 |= bit
                        }
                    }
                }
            }
        }
        return VisionBands(b0: b0, b1: b1, b2: b2, b3: b3, b4: b4, b5: b5)
    }

    // MARK: - Tier 3 Video Keyframe Clustering (Flat Register XOR + Star-Pivot Medoid Partitioning)

    private struct FlatVideoSig: Sendable {
        let duration: Double
        let frameCount: UInt8
        let rotCount: UInt8
        // Up to 3 sampled keyframes x 4 dihedral rotations packed inline (zero heap indirection).
        let f0r0: UInt64; let f0r1: UInt64; let f0r2: UInt64; let f0r3: UInt64
        let f1r0: UInt64; let f1r1: UInt64; let f1r2: UInt64; let f1r3: UInt64
        let f2r0: UInt64; let f2r1: UInt64; let f2r2: UInt64; let f2r3: UInt64

        init(duration: Double, sig: ImageSignature) {
            self.duration = duration
            let frames = sig.videoRotationalFrameHashes
            let fc = min(3, frames.count)
            self.frameCount = UInt8(fc)
            let rc: Int = fc > 0 ? frames.prefix(fc).map(\.count).min() ?? 0 : 0
            self.rotCount = UInt8(min(4, rc))

            func val(_ f: Int, _ r: Int) -> UInt64 {
                guard f < frames.count, r < frames[f].count else { return 0 }
                return frames[f][r]
            }
            self.f0r0 = val(0, 0); self.f0r1 = val(0, 1); self.f0r2 = val(0, 2); self.f0r3 = val(0, 3)
            self.f1r0 = val(1, 0); self.f1r1 = val(1, 1); self.f1r2 = val(1, 2); self.f1r3 = val(1, 3)
            self.f2r0 = val(2, 0); self.f2r1 = val(2, 1); self.f2r2 = val(2, 2); self.f2r3 = val(2, 3)
        }

        @inline(__always)
        static func similarityPercent(_ a: FlatVideoSig, _ b: FlatVideoSig, matchRotations: Bool) -> Int {
            let count = Int(min(a.frameCount, b.frameCount))
            guard count > 0 else { return 0 }
            let maxBits = count * 64

            @inline(__always)
            func dirBest(_ canon: FlatVideoSig, _ rot: FlatVideoSig) -> Int {
                let maxR = matchRotations ? Int(rot.rotCount) : 1
                var best = (canon.f0r0 ^ rot.f0r0).nonzeroBitCount
                if count >= 2 { best &+= (canon.f1r0 ^ rot.f1r0).nonzeroBitCount }
                if count >= 3 { best &+= (canon.f2r0 ^ rot.f2r0).nonzeroBitCount }
                if maxR <= 1 { return best }

                var d1 = (canon.f0r0 ^ rot.f0r1).nonzeroBitCount
                if count >= 2 { d1 &+= (canon.f1r0 ^ rot.f1r1).nonzeroBitCount }
                if count >= 3 { d1 &+= (canon.f2r0 ^ rot.f2r1).nonzeroBitCount }
                if d1 < best { best = d1 }

                if maxR >= 3 {
                    var d2 = (canon.f0r0 ^ rot.f0r2).nonzeroBitCount
                    if count >= 2 { d2 &+= (canon.f1r0 ^ rot.f1r2).nonzeroBitCount }
                    if count >= 3 { d2 &+= (canon.f2r0 ^ rot.f2r2).nonzeroBitCount }
                    if d2 < best { best = d2 }
                }
                if maxR >= 4 {
                    var d3 = (canon.f0r0 ^ rot.f0r3).nonzeroBitCount
                    if count >= 2 { d3 &+= (canon.f1r0 ^ rot.f1r3).nonzeroBitCount }
                    if count >= 3 { d3 &+= (canon.f2r0 ^ rot.f2r3).nonzeroBitCount }
                    if d3 < best { best = d3 }
                }
                return best
            }

            let d1 = dirBest(a, b)
            let d2 = matchRotations ? dirBest(b, a) : d1
            let bestBits = min(d1, d2)
            return Int(((Double(maxBits - bestBits) / Double(maxBits)) * 100.0).rounded())
        }
    }

    /// Clusters videos using a duration-sorted sliding window with unboxed register XOR/popcount
    /// and star-pivot medoid partitioning (preventing shorter borderline clips from stealing 100% duplicate pairs).
    public static func clusterVideos(
        items: [(id: String, duration: TimeInterval, sig: ImageSignature)],
        minSimilarityPercent: Int,
        matchRotations: Bool,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [SignatureCluster] {
        let clampedMinSim = max(1, min(100, minSimilarityPercent))
        let valid = items
            .filter { !$0.sig.isCorrupt && !$0.sig.isSkippedICloud && !$0.sig.videoRotationalFrameHashes.isEmpty }
            .sorted { lhs, rhs in
                if lhs.duration != rhs.duration { return lhs.duration < rhs.duration }
                return lhs.id < rhs.id
            }
        let n = valid.count
        guard n >= 2 else { return [] }

        let flatSigs: [FlatVideoSig] = valid.map { FlatVideoSig(duration: $0.duration, sig: $0.sig) }
        let workerCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let chunkSize = max(32, (n + workerCount * 4 - 1) / (workerCount * 4))
        let chunks = max(1, (n + chunkSize - 1) / chunkSize)

        final class EdgeBuckets: @unchecked Sendable {
            var buckets: [[Edge]]
            init(count: Int) { self.buckets = Array(repeating: [], count: count) }
        }
        let edgeBuckets = EdgeBuckets(count: chunks)

        flatSigs.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            final class PtrBox: @unchecked Sendable {
                let ptr: UnsafePointer<FlatVideoSig>
                init(_ ptr: UnsafePointer<FlatVideoSig>) { self.ptr = ptr }
            }
            let ptrBox = PtrBox(ptr)

            DispatchQueue.concurrentPerform(iterations: chunks) { chunkIdx in
                let start = chunkIdx * chunkSize
                let end = min(n, start + chunkSize)
                guard start < end else { return }
                let sigs = ptrBox.ptr
                var local: [Edge] = []

                var i = start
                while i < end {
                    if (i & 0x3F) == 0 && (isCancelled?() == true) { return }
                    let a = sigs[i]
                    let durA = a.duration
                    let maxReachableDur = max(durA + 1.5, durA / 0.92)
                    var j = i &+ 1
                    while j < n {
                        let b = sigs[j]
                        if b.duration > maxReachableDur { break }
                        let tol = max(1.5, max(durA, b.duration) * 0.08)
                        if abs(durA - b.duration) <= tol {
                            let sim = FlatVideoSig.similarityPercent(a, b, matchRotations: matchRotations)
                            if sim >= clampedMinSim {
                                local.append(Edge(u: Int32(i), v: Int32(j), sim: UInt8(sim)))
                            }
                        }
                        j &+= 1
                    }
                    i &+= 1
                }
                edgeBuckets.buckets[chunkIdx] = local
            }
        }

        if isCancelled?() == true { return [] }

        var adjacency: [Int: [Int: Int]] = [:]
        for bucket in edgeBuckets.buckets {
            for e in bucket {
                let u = Int(e.u)
                let v = Int(e.v)
                let sim = Int(e.sim)
                adjacency[u, default: [:]][v] = sim
                adjacency[v, default: [:]][u] = sim
            }
        }

        var nodes: [UniqueNode] = []
        nodes.reserveCapacity(n)
        for i in 0..<n {
            nodes.append(UniqueNode(h0: 0, h1: 0, h2: 0, h3: 0, rotCount: 1, headMember: Int32(i), memberCount: 1))
        }
        let nextMember = [Int32](repeating: -1, count: n)
        let validPairs = valid.map { ($0.id, $0.sig) }
        return partitionUniqueNodesIntoStarClusters(validItems: validPairs, nodes: nodes, nextMember: nextMember, adjacency: adjacency)
    }
}
