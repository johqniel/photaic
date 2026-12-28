import Accelerate
import CoreGraphics
import Foundation

nonisolated enum UniqueAssignmentStrategy: String, CaseIterable, Sendable {
    case ranked
    case sequential
}

nonisolated enum UniqueMosaicError: LocalizedError {
    case insufficientPhotos(required: Int, available: Int)
    case insufficientPhotosForWorstCase(required: Int, available: Int)

    var errorDescription: String? {
        switch self {
        case let .insufficientPhotos(required, available):
            return "Für die aktuelle Kachelplanung werden mindestens \(required) verschiedene Fotos benötigt; \(available) sind verfügbar. Bitte mehr Fotos scannen oder die Kachelgrößen ändern."
        case let .insufficientPhotosForWorstCase(required, available):
            return "Für das dynamische Mosaik werden im ungünstigsten Fall \(required) verschiedene Fotos benötigt; \(available) sind verfügbar. Bitte mehr Fotos scannen oder eine größere kleinste Kachel wählen."
        }
    }
}

nonisolated struct UniqueCandidate: Sendable {
    let row: Int
    let col: Int
    let span: Int
    let baseline: Double
    let matches: [DynamicMatch]

    var gain: Double { baseline - Double(matches[0].sse) }
}

nonisolated enum UniqueMosaic {
    static let rankedLimit = 8
    typealias FindAvailable = @Sendable ([Float], Int, Set<String>) async throws -> DynamicMatch?

    static func precedes(_ lhs: DynamicMatch, _ rhs: DynamicMatch) -> Bool {
        if lhs.sse != rhs.sse { return lhs.sse < rhs.sse }
        if lhs.sampleID.assetID != rhs.sampleID.assetID { return lhs.sampleID.assetID < rhs.sampleID.assetID }
        return lhs.sampleID.index < rhs.sampleID.index
    }

    static func topMatches(
        vector: [Float], span: Int, features: [DynamicFeature], limit: Int,
        excluding: Set<String> = [], previous: [DynamicMatch] = []
    ) -> [DynamicMatch] {
        var matches = previous
        for feature in features {
            guard !excluding.contains(feature.assetID),
                  let candidate = feature.vectorsBySpan[span], candidate.count == vector.count else { continue }
            var distance: Float = 0
            vDSP_distancesq(vector, 1, candidate, 1, &distance, vDSP_Length(vector.count))
            let match = DynamicMatch(sampleID: PhotoSampleID(assetID: feature.assetID, index: feature.sampleIndex), sse: distance)
            if let existing = matches.firstIndex(where: { $0.sampleID.assetID == feature.assetID }) {
                if precedes(match, matches[existing]) { matches[existing] = match }
            } else if matches.count < limit {
                matches.append(match)
            } else if let last = matches.last, precedes(match, last) {
                matches[matches.count - 1] = match
            } else {
                continue
            }
            matches.sort(by: precedes)
        }
        return matches
    }

    @concurrent
    static func scoreBatch(
        cells: [[Float]], rows: Int, cols: Int, spans: [Int], features: [DynamicFeature],
        previous: [Int: [[DynamicMatch]]], limit: Int, stride: Int, basePixels: Int, batchLabel: String,
        progress: @escaping DynamicMosaic.ScoreProgress
    ) async throws -> [Int: [[DynamicMatch]]] {
        guard rows > 0, cols > 0, cells.count == rows * cols, !features.isEmpty, limit > 0 else {
            throw DynamicMosaicError.invalidFeatures
        }
        var allMatches = previous
        for span in spans {
            let step = span == 1 ? 1 : stride
            let rowOrigins = Array(Swift.stride(from: 0, through: rows - span, by: step))
            let colOrigins = Array(Swift.stride(from: 0, through: cols - span, by: step))
            let count = rowOrigins.count * colOrigins.count
            let old = previous[span] ?? [[DynamicMatch]](repeating: [], count: count)
            guard old.count == count else { throw DynamicMosaicError.invalidFeatures }
            var found = old
            let status = "Suche Kacheln: \(span * basePixels) px \(batchLabel)"
            await progress(span, status, 0, count)
            try await withThrowingTaskGroup(of: (Int, [[DynamicMatch]]).self) { group in
                for (rowIndex, row) in rowOrigins.enumerated() {
                    group.addTask {
                        try Task.checkCancellation()
                        var result: [[DynamicMatch]] = []
                        for (colIndex, col) in colOrigins.enumerated() {
                            let vector = span == 1 ? cells[row * cols + col]
                                : DynamicMosaic.vector(cells: cells, row: row, col: col, span: span, cols: cols)
                            let ranking = topMatches(
                                vector: vector, span: span, features: features, limit: limit,
                                previous: old[rowIndex * colOrigins.count + colIndex]
                            )
                            guard !ranking.isEmpty else { throw DynamicMosaicError.invalidFeatures }
                            result.append(ranking)
                        }
                        return (rowIndex, result)
                    }
                }
                var done = 0
                for try await (rowIndex, row) in group {
                    for (colIndex, ranking) in row.enumerated() {
                        found[rowIndex * colOrigins.count + colIndex] = ranking
                    }
                    done += colOrigins.count
                    await progress(span, status, done, count)
                }
            }
            allMatches[span] = found
        }
        return allMatches
    }

    @concurrent
    static func dynamicPlan(
        cells: [[Float]], rows: Int, cols: Int, spans: [Int], matches: [Int: [[DynamicMatch]]],
        baseFeatures: [DynamicFeature], photoCount: Int, strategy: UniqueAssignmentStrategy,
        stride: Int, bigTilePriority: BigTilePriority? = nil,
        findAvailable: @escaping FindAvailable, progress: @escaping DynamicMosaic.OverallProgress
    ) async throws -> [DynamicTile] {
        guard let base = matches[1], base.count == rows * cols, base.allSatisfy({ !$0.isEmpty }) else {
            throw DynamicMosaicError.invalidFeatures
        }
        let prefix = DynamicMosaic.prefixSums(base.map { Double($0[0].sse) }, rows: rows, cols: cols)
        var candidates: [UniqueCandidate] = []
        for span in spans where span > 1 {
            let rowsAtSpan = Array(Swift.stride(from: 0, through: rows - span, by: stride))
            let colsAtSpan = Array(Swift.stride(from: 0, through: cols - span, by: stride))
            guard let ranking = matches[span], ranking.count == rowsAtSpan.count * colsAtSpan.count else {
                throw DynamicMosaicError.invalidFeatures
            }
            for (r, row) in rowsAtSpan.enumerated() {
                for (c, col) in colsAtSpan.enumerated() {
                    let options = ranking[r * colsAtSpan.count + c]
                    guard let best = options.first else { throw DynamicMosaicError.invalidFeatures }
                    let baseline = DynamicMosaic.baseline(prefix, row: row, col: col, span: span, cols: cols)
                    if baseline > Double(best.sse) {
                        candidates.append(UniqueCandidate(row: row, col: col, span: span, baseline: baseline, matches: options))
                    }
                }
            }
        }
        candidates.sort {
            if $0.gain != $1.gain { return $0.gain > $1.gain }
            if $0.row != $1.row { return $0.row < $1.row }
            if $0.col != $1.col { return $0.col < $1.col }
            if $0.matches[0].sampleID.assetID != $1.matches[0].sampleID.assetID {
                return $0.matches[0].sampleID.assetID < $1.matches[0].sampleID.assetID
            }
            return $0.span < $1.span
        }
        var used = Set<String>()
        var covered = [Bool](repeating: false, count: rows * cols)
        var tiles: [DynamicTile] = []
        if let priority = bigTilePriority {
            let specialSpans = spans.filter { $0 > 1 }.sorted(by: >).prefix(priority.largestTileCount)
            await progress("Platziere große Kacheln mit Priorität...", 0, priority.placementCount * specialSpans.count, 0.82)
            var placed = 0
            for span in specialSpans {
                let spanCandidates = candidates.filter { $0.span == span }
                    .sorted {
                        if $0.gain != $1.gain { return $0.gain > $1.gain }
                        if $0.row != $1.row { return $0.row < $1.row }
                        return $0.col < $1.col
                    }
                var spanPlaced = 0
                for candidate in spanCandidates where spanPlaced < priority.placementCount {
                    try Task.checkCancellation()
                    var free = true
                    for row in candidate.row..<(candidate.row + candidate.span) {
                        for col in candidate.col..<(candidate.col + candidate.span) where covered[row * cols + col] {
                            free = false
                        }
                    }
                    guard free, used.count < photoCount else { continue }
                    let match: DynamicMatch?
                    switch strategy {
                    case .ranked:
                        if let available = candidate.matches.first(where: { !used.contains($0.sampleID.assetID) }) {
                            match = available
                        } else if candidate.matches.count < min(rankedLimit, photoCount) ||
                                    Double(candidate.matches[candidate.matches.count - 1].sse) >= candidate.baseline {
                            match = nil
                        } else {
                            let vector = DynamicMosaic.vector(
                                cells: cells, row: candidate.row, col: candidate.col, span: candidate.span, cols: cols
                            )
                            match = try await findAvailable(vector, candidate.span, used)
                        }
                    case .sequential:
                        if let best = candidate.matches.first, !used.contains(best.sampleID.assetID) {
                            match = best
                        } else {
                            let vector = DynamicMosaic.vector(
                                cells: cells, row: candidate.row, col: candidate.col, span: candidate.span, cols: cols
                            )
                            match = try await findAvailable(vector, candidate.span, used)
                        }
                    }
                    if let match, candidate.baseline > Double(match.sse) {
                        let id = match.sampleID
                        tiles.append(DynamicTile(row: candidate.row, col: candidate.col, span: candidate.span,
                                                 assetID: id.assetID, sampleIndex: id.index,
                                                 gain: candidate.baseline - Double(match.sse)))
                        used.insert(id.assetID)
                        for row in candidate.row..<(candidate.row + candidate.span) {
                            for col in candidate.col..<(candidate.col + candidate.span) {
                                covered[row * cols + col] = true
                            }
                        }
                        spanPlaced += 1
                        placed += 1
                    }
                }
                await progress("Platziere große Kacheln mit Priorität...", placed,
                               priority.placementCount * specialSpans.count, 0.82)
            }
        }
        await progress("Wähle große Kacheln ohne Wiederholung...", 0, candidates.count, 0.85)
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            var free = true
            for row in candidate.row..<(candidate.row + candidate.span) {
                for col in candidate.col..<(candidate.col + candidate.span) where covered[row * cols + col] { free = false }
            }
            if free && used.count < photoCount {
                let match: DynamicMatch?
                switch strategy {
                case .ranked:
                    if let available = candidate.matches.first(where: { !used.contains($0.sampleID.assetID) }) {
                        match = available
                    } else if candidate.matches.count < min(rankedLimit, photoCount) ||
                                Double(candidate.matches[candidate.matches.count - 1].sse) >= candidate.baseline {
                        match = nil
                    } else {
                        await progress("Suche ein ungenutztes Foto für die Kachel...", index, candidates.count,
                                       0.85 + 0.025 * Double(index) / Double(candidates.count))
                        let vector = DynamicMosaic.vector(
                            cells: cells, row: candidate.row, col: candidate.col, span: candidate.span, cols: cols
                        )
                        match = try await findAvailable(vector, candidate.span, used)
                    }
                case .sequential:
                    if let best = candidate.matches.first, !used.contains(best.sampleID.assetID) {
                        match = best
                    } else {
                        await progress("Suche ein ungenutztes Foto für die Kachel...", index, candidates.count,
                                       0.85 + 0.025 * Double(index) / Double(candidates.count))
                        let vector = DynamicMosaic.vector(
                            cells: cells, row: candidate.row, col: candidate.col, span: candidate.span, cols: cols
                        )
                        match = try await findAvailable(vector, candidate.span, used)
                    }
                }
                if let match, candidate.baseline > Double(match.sse) {
                    let id = match.sampleID
                    tiles.append(DynamicTile(row: candidate.row, col: candidate.col, span: candidate.span,
                                             assetID: id.assetID, sampleIndex: id.index,
                                             gain: candidate.baseline - Double(match.sse)))
                    used.insert(id.assetID)
                    for row in candidate.row..<(candidate.row + candidate.span) {
                        for col in candidate.col..<(candidate.col + candidate.span) { covered[row * cols + col] = true }
                    }
                }
            }
            if (index + 1).isMultiple(of: 10) || index + 1 == candidates.count {
                await progress("Wähle große Kacheln ohne Wiederholung...", index + 1, candidates.count,
                               0.85 + 0.025 * Double(index + 1) / Double(candidates.count))
            }
        }
        var remaining = covered.indices.filter { !covered[$0] }
        guard photoCount - used.count >= remaining.count else {
            throw UniqueMosaicError.insufficientPhotos(required: used.count + remaining.count, available: photoCount)
        }
        if strategy == .ranked {
            remaining.sort {
                if base[$0][0].sse != base[$1][0].sse { return base[$0][0].sse > base[$1][0].sse }
                return $0 < $1
            }
        }
        await progress("Fülle übrige Kacheln ohne Wiederholung...", 0, remaining.count, 0.875)
        for (done, index) in remaining.enumerated() {
            try Task.checkCancellation()
            let match: DynamicMatch?
            if strategy == .ranked, let available = base[index].first(where: { !used.contains($0.sampleID.assetID) }) {
                match = available
            } else {
                match = topMatches(vector: cells[index], span: 1, features: baseFeatures, limit: 1, excluding: used).first
            }
            guard let match else { throw DynamicMosaicError.invalidFeatures }
            used.insert(match.sampleID.assetID)
            tiles.append(DynamicTile(row: index / cols, col: index % cols, span: 1, assetID: match.sampleID.assetID,
                                     sampleIndex: match.sampleID.index, gain: 0))
            if (done + 1).isMultiple(of: 10) || done + 1 == remaining.count {
                await progress("Fülle übrige Kacheln ohne Wiederholung...", done + 1, remaining.count,
                               0.875 + 0.025 * Double(done + 1) / Double(remaining.count))
            }
        }
        return tiles
    }

    @concurrent
    static func uniformPlan(
        target: CGImage, rows: Int, cols: Int, analysis: [ImageFeature], strategy: UniqueAssignmentStrategy,
        progress: @escaping DynamicMosaic.OverallProgress
    ) async throws -> [[PhotoSampleID?]] {
        let photoCount = Set(analysis.map(\.sampleID.assetID)).count
        let tileCount = rows * cols
        guard photoCount >= tileCount else {
            throw UniqueMosaicError.insufficientPhotos(required: tileCount, available: photoCount)
        }
        let features = analysis.map {
            DynamicFeature(assetID: $0.sampleID.assetID, sampleIndex: $0.sampleID.index, vectorsBySpan: [1: $0.featureVector])
        }
        func cellVector(_ index: Int) throws -> [Float] {
            let rect = CGRect(x: (index % cols) * 8, y: (index / cols) * 8, width: 8, height: 8)
            guard let crop = target.cropping(to: rect) else { throw DynamicMosaicError.invalidImage }
            let vector = MosaicEngine.extractPixels(from: crop)
            guard vector.count == 192 else { throw DynamicMosaicError.invalidFeatures }
            return vector
        }
        var rankings = [[DynamicMatch]](repeating: [], count: tileCount)
        if strategy == .ranked {
            await progress("Suche beste Fotos je Kachel...", 0, tileCount, 0.05)
            try await withThrowingTaskGroup(of: (Int, [[DynamicMatch]]).self) { group in
                for row in 0..<rows {
                    group.addTask {
                        try Task.checkCancellation()
                        var matches: [[DynamicMatch]] = []
                        for col in 0..<cols {
                            let vector = try cellVector(row * cols + col)
                            let found = topMatches(vector: vector, span: 1, features: features, limit: rankedLimit)
                            guard !found.isEmpty else { throw DynamicMosaicError.invalidFeatures }
                            matches.append(found)
                        }
                        return (row, matches)
                    }
                }
                var done = 0
                for try await (row, matches) in group {
                    for col in 0..<cols { rankings[row * cols + col] = matches[col] }
                    done += cols
                    await progress("Suche beste Fotos je Kachel...", done, tileCount, 0.05 + 0.55 * Double(done) / Double(tileCount))
                }
            }
        }
        var order = Array(0..<tileCount)
        if strategy == .ranked {
            order.sort {
                if rankings[$0][0].sse != rankings[$1][0].sse { return rankings[$0][0].sse > rankings[$1][0].sse }
                return $0 < $1
            }
        }
        var grid = [[PhotoSampleID?]](repeating: [PhotoSampleID?](repeating: nil, count: cols), count: rows)
        var used = Set<String>()
        let start = strategy == .ranked ? 0.60 : 0.05
        await progress("Ordne Fotos ohne Wiederholung zu...", 0, tileCount, start)
        for (done, index) in order.enumerated() {
            try Task.checkCancellation()
            let match: DynamicMatch?
            if strategy == .ranked, let available = rankings[index].first(where: { !used.contains($0.sampleID.assetID) }) {
                match = available
            } else {
                match = topMatches(vector: try cellVector(index), span: 1, features: features, limit: 1, excluding: used).first
            }
            guard let match else { throw DynamicMosaicError.invalidFeatures }
            used.insert(match.sampleID.assetID)
            grid[index / cols][index % cols] = match.sampleID
            if (done + 1).isMultiple(of: 10) || done + 1 == tileCount {
                await progress("Ordne Fotos ohne Wiederholung zu...", done + 1, tileCount,
                               start + (0.85 - start) * Double(done + 1) / Double(tileCount))
            }
        }
        return grid
    }
}
