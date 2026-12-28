import Accelerate
import CoreGraphics
import Foundation
import Photos

#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated struct DynamicTile: Sendable {
    let row: Int
    let col: Int
    let span: Int
    let assetID: String
    let sampleIndex: Int
    let gain: Double

    init(row: Int, col: Int, span: Int, assetID: String, sampleIndex: Int = 0, gain: Double) {
        self.row = row
        self.col = col
        self.span = span
        self.assetID = assetID
        self.sampleIndex = sampleIndex
        self.gain = gain
    }

    var sampleID: PhotoSampleID { PhotoSampleID(assetID: assetID, index: sampleIndex) }

    func overlaps(_ other: DynamicTile) -> Bool {
        col < other.col + other.span && other.col < col + span &&
        row < other.row + other.span && other.row < row + span
    }
}

nonisolated struct BigTilePriority: Sendable, Equatable {
    let largestTileCount: Int
    let placementCount: Int

    init(largestTileCount: Int, placementCount: Int) {
        self.largestTileCount = largestTileCount
        self.placementCount = placementCount
    }
}

nonisolated struct DynamicFeature: Sendable {
    let assetID: String
    let sampleIndex: Int
    let vectorsBySpan: [Int: [Float]]

    init(assetID: String, sampleIndex: Int = 0, vectorsBySpan: [Int: [Float]]) {
        self.assetID = assetID
        self.sampleIndex = sampleIndex
        self.vectorsBySpan = vectorsBySpan
    }
}

nonisolated struct DynamicMatch: Sendable {
    let sampleID: PhotoSampleID
    let sse: Float
}

nonisolated struct DynamicWorkEstimate: Sendable {
    let photoCount: Int
    let spans: [Int]
    let featureUnits: Double
    let scoreUnits: [Int: Double]
    let totalUnitsPerPhoto: Double

    init(photoCount: Int, rows: Int, cols: Int, spans: [Int], stride: Int) {
        self.photoCount = photoCount
        self.spans = spans
        self.featureUnits = spans.reduce(0) { $0 + Double($1 * $1) }
        self.scoreUnits = Dictionary(uniqueKeysWithValues: spans.map { span in
            let step = span == 1 ? 1 : stride
            let windows = ((rows - span) / step + 1) * ((cols - span) / step + 1)
            return (span, Double(windows) * Double(span * span))
        })
        self.totalUnitsPerPhoto = featureUnits + scoreUnits.values.reduce(0, +)
    }

    func features(batchStart: Int, completed: Int) -> Double {
        let work = Double(batchStart) * totalUnitsPerPhoto + Double(completed) * featureUnits
        return fraction(work)
    }

    func scoring(batchStart: Int, batchSize: Int, span: Int, completed: Int, total: Int) -> Double {
        func units(for span: Int) -> Double {
            guard let units = scoreUnits[span] else { preconditionFailure("Unknown tile span") }
            return units
        }
        let previous = spans.prefix { $0 != span }.reduce(0.0) { $0 + units(for: $1) }
        let current = units(for: span) * Double(completed) / Double(total)
        let work = Double(batchStart) * totalUnitsPerPhoto
            + Double(batchSize) * (featureUnits + previous + current)
        return fraction(work)
    }

    private func fraction(_ work: Double) -> Double {
        0.05 + 0.80 * work / (Double(photoCount) * totalUnitsPerPhoto)
    }
}

nonisolated enum DynamicMosaicError: LocalizedError {
    case invalidImage
    case imageSmallerThanTile
    case grayscaleFailed
    case photoUnavailable
    case invalidFeatures
    case invalidTiling
    case renderingFailed

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "Das Zielbild konnte nicht verarbeitet werden."
        case .imageSmallerThanTile: return "Das Zielbild ist kleiner als die gewählte kleinste Kachel."
        case .grayscaleFailed: return "Das Zielbild konnte nicht in Schwarz-Weiß umgewandelt werden."
        case .photoUnavailable: return "Ein benötigtes Galeriebild konnte nicht geladen werden."
        case .invalidFeatures: return "Die Bildmerkmale konnten nicht berechnet werden."
        case .invalidTiling: return "Das Mosaikraster ist unvollständig oder überlappt."
        case .renderingFailed: return "Das Mosaikbild konnte nicht erstellt werden."
        }
    }
}

nonisolated enum DynamicMosaic {
    static let baseCellPixels = 32
    static let baseFeatureDim = 8
    static let tileSpans = [1, 2, 4, 8]
    static let availableSizes = [8, 16, 32, 64, 128, 256, 512, 1024]
    static let strideInCells = 1
    static let exactSolverClusterLimit = 25

    typealias Progress = @MainActor @Sendable (String, Int, Int) -> Void
    typealias OverallProgress = @MainActor @Sendable (String, Int, Int, Double) -> Void
    typealias ScoreProgress = @MainActor @Sendable (Int, String, Int, Int) -> Void

    @concurrent
    static func build(
        target: CGImage,
        assetIDs: [String],
        sampler: PhotoSamplerMode,
        blackAndWhite: Bool,
        uniqueStrategy: UniqueAssignmentStrategy?,
        bigTilePriority: BigTilePriority? = nil,
        searchStride: Int,
        minimumTileSize: Int,
        maximumTileSize: Int,
        outputTileSize: Int,
        progress: @escaping OverallProgress
    ) async throws -> CGImage {
        guard !assetIDs.isEmpty, outputTileSize > 0, (1...2).contains(searchStride), availableSizes.contains(minimumTileSize),
              availableSizes.contains(maximumTileSize), minimumTileSize <= maximumTileSize,
              bigTilePriority.map({ $0.largestTileCount > 0 && $0.placementCount > 0 }) ?? true else {
            throw DynamicMosaicError.invalidFeatures
        }
        let (rows, cols) = gridSize(width: target.width, height: target.height,
                                    minimumTileSize: minimumTileSize)
        guard rows > 0, cols > 0 else { throw DynamicMosaicError.imageSmallerThanTile }
        _ = try MosaicOutput.dimensions(rows: rows, cols: cols, tileSize: outputTileSize)
        let spans = spans(minimum: minimumTileSize, maximum: maximumTileSize, rows: rows, cols: cols)
        let photoCount = Set(assetIDs).count
        if uniqueStrategy != nil, photoCount < rows * cols {
            throw UniqueMosaicError.insufficientPhotosForWorstCase(required: rows * cols, available: photoCount)
        }
        let targetCells = try targetCells(from: target, rows: rows, cols: cols, minimumTileSize: minimumTileSize)

        await progress("Lade Galerie-Daten...", 0, 0, 0.02)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count == assetIDs.count else { throw DynamicMosaicError.photoUnavailable }
        let bytesPerPhoto = spans.reduce(0) { $0 + 4 * 3 * baseFeatureDim * baseFeatureDim * $1 * $1 } * sampler.sampleCount
        let batchSize = max(1, min(assets.count, (64 * 1024 * 1024) / bytesPerPhoto))
        let estimate = DynamicWorkEstimate(
            photoCount: assets.count, rows: rows, cols: cols, spans: spans,
            stride: uniqueStrategy == nil ? strideInCells : searchStride
        )
        var matches: [Int: [DynamicMatch?]] = [:]
        var uniqueMatches: [Int: [[DynamicMatch]]] = [:]
        var baseFeatures: [DynamicFeature] = []
        var cachedSpans: Set<Int> = [1]
        var cacheBudget = 64 * 1024 * 1024
        if uniqueStrategy != nil {
            for span in spans where span > 1 {
                let perPhoto = 4 * 3 * baseFeatureDim * baseFeatureDim * span * span * sampler.sampleCount
                if assets.count <= cacheBudget / perPhoto {
                    cachedSpans.insert(span)
                    cacheBudget -= perPhoto * assets.count
                }
            }
        }
        for start in stride(from: 0, to: assets.count, by: batchSize) {
            var features: [DynamicFeature] = []
            let end = min(start + batchSize, assets.count)
            let batchCount = end - start
            let featureStatus = "Berechne Bildmerkmale: Fotos \(start + 1)–\(end) / \(assets.count)"
            await progress(featureStatus, 0, batchCount, estimate.features(batchStart: start, completed: 0))
            for index in start..<end {
                try Task.checkCancellation()
                let asset = assets.object(at: index)
                let photoFeatures: [DynamicFeature] = try autoreleasepool {
                    guard let image = PhotoSampler.load(asset: asset, mode: sampler,
                                                        sampleSize: baseFeatureDim * (spans.max() ?? 1)) else {
                        throw DynamicMosaicError.photoUnavailable
                    }
                    return try (0..<sampler.sampleCount).map { sampleIndex in
                        guard let crop = PhotoSampler.sample(
                            image, mode: sampler, index: sampleIndex, blackAndWhite: blackAndWhite
                        ) else {
                            throw DynamicMosaicError.invalidFeatures
                        }
                        var vectors: [Int: [Float]] = [:]
                        for span in spans {
                            let dim = baseFeatureDim * span
                            guard let rgb = pixels(from: crop, width: dim, height: dim) else {
                                throw DynamicMosaicError.invalidFeatures
                            }
                            vectors[span] = cells(from: rgb, cols: span, rows: span, cellDim: baseFeatureDim).flatMap { $0 }
                        }
                        return DynamicFeature(assetID: asset.localIdentifier, sampleIndex: sampleIndex, vectorsBySpan: vectors)
                    }
                }
                features.append(contentsOf: photoFeatures)
                if uniqueStrategy != nil {
                    for feature in photoFeatures {
                        guard let base = feature.vectorsBySpan[1] else { throw DynamicMosaicError.invalidFeatures }
                        var vectors = [1: base]
                        for span in cachedSpans where span > 1 {
                            guard let vector = feature.vectorsBySpan[span] else { throw DynamicMosaicError.invalidFeatures }
                            vectors[span] = vector
                        }
                        baseFeatures.append(DynamicFeature(
                            assetID: feature.assetID, sampleIndex: feature.sampleIndex, vectorsBySpan: vectors
                        ))
                    }
                }
                if (index + 1).isMultiple(of: 10) || index + 1 == end {
                    let completed = index + 1 - start
                    await progress(featureStatus, completed, batchCount,
                                   estimate.features(batchStart: start, completed: completed))
                }
            }
            let report: ScoreProgress = { span, status, completed, total in
                progress(status, completed, total, estimate.scoring(
                    batchStart: start, batchSize: batchCount, span: span, completed: completed, total: total
                ))
            }
            if let uniqueStrategy {
                uniqueMatches = try await UniqueMosaic.scoreBatch(
                    cells: targetCells, rows: rows, cols: cols, spans: spans, features: features,
                    previous: uniqueMatches, limit: uniqueStrategy == .ranked ? UniqueMosaic.rankedLimit : 1,
                    stride: searchStride, basePixels: minimumTileSize,
                    batchLabel: "Fotos \(start + 1)–\(end) / \(assets.count)", progress: report
                )
            } else {
                matches = try await scoreBatch(
                    cells: targetCells, rows: rows, cols: cols, spans: spans, features: features,
                    previous: matches, basePixels: minimumTileSize,
                    batchLabel: "Fotos \(start + 1)–\(end) / \(assets.count)", progress: report
                )
            }
        }
        await progress("Optimiere Kachelanordnung...", 0, 0, 0.85)
        let tiles: [DynamicTile]
        if let uniqueStrategy {
            let cachedFeatures = baseFeatures
            let availableSpans = cachedSpans
            tiles = try await UniqueMosaic.dynamicPlan(
                cells: targetCells, rows: rows, cols: cols, spans: spans, matches: uniqueMatches,
                baseFeatures: baseFeatures, photoCount: assets.count, strategy: uniqueStrategy, stride: searchStride,
                bigTilePriority: bigTilePriority,
                findAvailable: { vector, span, used in
                    if availableSpans.contains(span) {
                        return UniqueMosaic.topMatches(
                            vector: vector, span: span, features: cachedFeatures, limit: 1, excluding: used
                        ).first
                    }
                    return try await findAvailableMatch(
                        vector: vector, span: span, excluding: used, assetIDs: assetIDs,
                        sampler: sampler, blackAndWhite: blackAndWhite, maxSpan: spans.max() ?? 1
                    )
                }, progress: progress
            )
        } else {
            tiles = try await finishPlan(matches: matches, rows: rows, cols: cols, spans: spans,
                                         bigTilePriority: bigTilePriority) { status, completed, total in
                progress(status, completed, total, 0.85)
            }
        }
        await progress("Lade ausgewählte Bilder...", 0, 0, 0.90)
        var maxSpans: [PhotoSampleID: Int] = [:]
        for tile in tiles {
            maxSpans[tile.sampleID] = max(maxSpans[tile.sampleID] ?? 0, tile.span)
        }
        let grouped = Dictionary(grouping: maxSpans.keys, by: \.assetID)
        let selected = PHAsset.fetchAssets(withLocalIdentifiers: Array(grouped.keys), options: nil)
        guard selected.count == grouped.count else { throw DynamicMosaicError.photoUnavailable }
        var images: [PhotoSampleID: CGImage] = [:]
        for index in 0..<selected.count {
            try Task.checkCancellation()
            let asset = selected.object(at: index)
            guard let ids = grouped[asset.localIdentifier],
                  let span = ids.compactMap({ maxSpans[$0] }).max(),
                  let image = PhotoSampler.load(asset: asset, mode: sampler, sampleSize: span * outputTileSize) else {
                throw DynamicMosaicError.photoUnavailable
            }
            for id in ids {
                guard let crop = PhotoSampler.sample(image, mode: sampler, index: id.index, blackAndWhite: blackAndWhite) else {
                    throw DynamicMosaicError.photoUnavailable
                }
                images[id] = crop
            }
            if (index + 1).isMultiple(of: 10) || index + 1 == selected.count {
                await progress("Lade ausgewählte Bilder...", index + 1, selected.count,
                               0.90 + 0.08 * Double(index + 1) / Double(selected.count))
            }
        }
        await progress("Setze dynamisches Mosaik zusammen...", 0, 0, 0.98)
        return try render(tiles: tiles, images: images, rows: rows, cols: cols, tileSize: outputTileSize)
    }

    static func spans(minimum: Int, maximum: Int, rows: Int, cols: Int) -> [Int] {
        availableSizes.filter {
            $0 >= minimum && $0 <= maximum && $0 / minimum <= min(rows, cols)
        }.map { $0 / minimum }
    }

    static func gridSize(width: Int, height: Int, minimumTileSize: Int) -> (rows: Int, cols: Int) {
        (height / minimumTileSize, width / minimumTileSize)
    }

    static func targetCells(from image: CGImage, rows: Int, cols: Int, minimumTileSize: Int) throws -> [[Float]] {
        let cropWidth = cols * minimumTileSize
        let cropHeight = rows * minimumTileSize
        let rect = CGRect(x: (image.width - cropWidth) / 2, y: (image.height - cropHeight) / 2,
                          width: cropWidth, height: cropHeight)
        guard let cropped = image.cropping(to: rect),
              let rgb = pixels(from: cropped, width: cols * baseFeatureDim, height: rows * baseFeatureDim) else {
            throw DynamicMosaicError.invalidImage
        }
        return cells(from: rgb, cols: cols, rows: rows, cellDim: baseFeatureDim)
    }

    @concurrent
    static func findAvailableMatch(
        vector: [Float], span: Int, excluding: Set<String>, assetIDs: [String],
        sampler: PhotoSamplerMode, blackAndWhite: Bool, maxSpan: Int
    ) async throws -> DynamicMatch? {
        let remainingIDs = assetIDs.filter { !excluding.contains($0) }
        guard !remainingIDs.isEmpty else { return nil }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: remainingIDs, options: nil)
        guard assets.count == remainingIDs.count else { throw DynamicMosaicError.photoUnavailable }
        var best: [DynamicMatch] = []
        for index in 0..<assets.count {
            try Task.checkCancellation()
            let asset = assets.object(at: index)
            best = try autoreleasepool {
                guard let image = PhotoSampler.load(asset: asset, mode: sampler, sampleSize: baseFeatureDim * maxSpan) else {
                    throw DynamicMosaicError.photoUnavailable
                }
                var features: [DynamicFeature] = []
                for sampleIndex in 0..<sampler.sampleCount {
                    guard let crop = PhotoSampler.sample(image, mode: sampler, index: sampleIndex, blackAndWhite: blackAndWhite),
                          let pixels = pixels(from: crop, width: baseFeatureDim * span, height: baseFeatureDim * span) else {
                        throw DynamicMosaicError.invalidFeatures
                    }
                    let cells = cells(from: pixels, cols: span, rows: span, cellDim: baseFeatureDim)
                    features.append(DynamicFeature(assetID: asset.localIdentifier, sampleIndex: sampleIndex,
                                                   vectorsBySpan: [span: cells.flatMap { $0 }]))
                }
                return UniqueMosaic.topMatches(vector: vector, span: span, features: features, limit: 1, previous: best)
            }
        }
        return best.first
    }

    static func pixels(from image: CGImage, width: Int, height: Int) -> [Float]? {
        guard width > 0, height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let success = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
            let drawWidth = CGFloat(image.width) * scale
            let drawHeight = CGFloat(image.height) * scale
            context.draw(image, in: CGRect(
                x: (CGFloat(width) - drawWidth) / 2, y: (CGFloat(height) - drawHeight) / 2,
                width: drawWidth, height: drawHeight
            ))
            return true
        }
        guard success else { return nil }
        var result: [Float] = []
        result.reserveCapacity(width * height * 3)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            result.append(Float(bytes[index]) / 255)
            result.append(Float(bytes[index + 1]) / 255)
            result.append(Float(bytes[index + 2]) / 255)
        }
        return result
    }

    static func cells(from rgb: [Float], cols: Int, rows: Int, cellDim: Int) -> [[Float]] {
        let imageWidth = cols * cellDim
        var result: [[Float]] = []
        result.reserveCapacity(cols * rows)
        for row in 0..<rows {
            for col in 0..<cols {
                var cell: [Float] = []
                cell.reserveCapacity(cellDim * cellDim * 3)
                for y in 0..<cellDim {
                    let start = ((row * cellDim + y) * imageWidth + col * cellDim) * 3
                    cell.append(contentsOf: rgb[start..<(start + cellDim * 3)])
                }
                result.append(cell)
            }
        }
        return result
    }

    static func vector(cells: [[Float]], row: Int, col: Int, span: Int, cols: Int) -> [Float] {
        var vector: [Float] = []
        vector.reserveCapacity(span * span * cells[0].count)
        for r in row..<(row + span) {
            for c in col..<(col + span) {
                vector.append(contentsOf: cells[r * cols + c])
            }
        }
        return vector
    }

    static func bestMatch(_ vector: [Float], features: [DynamicFeature], span: Int) -> DynamicMatch? {
        var best: DynamicMatch?
        for feature in features {
            guard let candidate = feature.vectorsBySpan[span], candidate.count == vector.count else { continue }
            var distance: Float = 0
            vDSP_distancesq(vector, 1, candidate, 1, &distance, vDSP_Length(vector.count))
            if best.map({ distance < $0.sse }) ?? true {
                best = DynamicMatch(sampleID: PhotoSampleID(assetID: feature.assetID, index: feature.sampleIndex), sse: distance)
            }
        }
        return best
    }

    @concurrent
    static func plan(
        cells: [[Float]], rows: Int, cols: Int, features: [DynamicFeature],
        progress: @escaping Progress
    ) async throws -> [DynamicTile] {
        let spans = tileSpans.filter { $0 <= rows && $0 <= cols }
        let matches = try await scoreBatch(cells: cells, rows: rows, cols: cols, spans: spans,
                                           features: features, previous: [:], basePixels: baseCellPixels,
                                           batchLabel: "") { _, status, completed, total in
            progress(status, completed, total)
        }
        return try await finishPlan(matches: matches, rows: rows, cols: cols, spans: spans, progress: progress)
    }

    @concurrent
    static func scoreBatch(
        cells: [[Float]], rows: Int, cols: Int, spans: [Int], features: [DynamicFeature],
        previous: [Int: [DynamicMatch?]], basePixels: Int, batchLabel: String, progress: @escaping ScoreProgress
    ) async throws -> [Int: [DynamicMatch?]] {
        guard rows > 0, cols > 0, cells.count == rows * cols, !features.isEmpty else {
            throw DynamicMosaicError.invalidFeatures
        }
        var allMatches = previous
        for span in spans {
            let origins = Array(stride(from: 0, through: rows - span, by: strideInCells))
            let columnOrigins = Array(stride(from: 0, through: cols - span, by: strideInCells))
            let count = origins.count * columnOrigins.count
            var best = previous[span] ?? [DynamicMatch?](repeating: nil, count: count)
            guard best.count == count else { throw DynamicMosaicError.invalidFeatures }
            let status = "Suche Kacheln: \(span * basePixels) px \(batchLabel)"
            await progress(span, status, 0, count)
            try await withThrowingTaskGroup(of: (Int, [DynamicMatch]).self) { group in
                for (rowIndex, row) in origins.enumerated() {
                    group.addTask {
                        try Task.checkCancellation()
                        var result: [DynamicMatch] = []
                        for col in columnOrigins {
                            let target = span == 1 ? cells[row * cols + col]
                                : vector(cells: cells, row: row, col: col, span: span, cols: cols)
                            guard let match = bestMatch(target, features: features, span: span) else {
                                throw DynamicMosaicError.invalidFeatures
                            }
                            result.append(match)
                        }
                        return (rowIndex, result)
                    }
                }
                var done = 0
                for try await (rowIndex, found) in group {
                    for (colIndex, match) in found.enumerated() {
                        let index = rowIndex * columnOrigins.count + colIndex
                        if best[index].map({ match.sse < $0.sse }) ?? true { best[index] = match }
                    }
                    done += columnOrigins.count
                    await progress(span, status, done, count)
                }
            }
            allMatches[span] = best
        }
        return allMatches
    }

    @concurrent
    static func finishPlan(
        matches: [Int: [DynamicMatch?]], rows: Int, cols: Int, spans: [Int],
        bigTilePriority: BigTilePriority? = nil, progress: @escaping Progress
    ) async throws -> [DynamicTile] {
        guard let base = matches[1], base.count == rows * cols, base.allSatisfy({ $0 != nil }) else {
            throw DynamicMosaicError.invalidFeatures
        }
        let baseMatches = base.compactMap { $0 }
        let prefix = prefixSums(baseMatches.map { Double($0.sse) }, rows: rows, cols: cols)
        var candidates: [DynamicTile] = []
        for span in spans where span > 1 {
            let origins = Array(stride(from: 0, through: rows - span, by: strideInCells))
            let columnOrigins = Array(stride(from: 0, through: cols - span, by: strideInCells))
            guard let found = matches[span], found.count == origins.count * columnOrigins.count else {
                throw DynamicMosaicError.invalidFeatures
            }
            for (rowIndex, row) in origins.enumerated() {
                for (colIndex, col) in columnOrigins.enumerated() {
                    guard let match = found[rowIndex * columnOrigins.count + colIndex] else {
                        throw DynamicMosaicError.invalidFeatures
                    }
                    let gain = baseline(prefix, row: row, col: col, span: span, cols: cols) - Double(match.sse)
                    if gain > 0 {
                        candidates.append(DynamicTile(row: row, col: col, span: span, assetID: match.sampleID.assetID,
                                                      sampleIndex: match.sampleID.index, gain: gain))
                    }
                }
            }
        }
        var covered = [Bool](repeating: false, count: rows * cols)
        var result: [DynamicTile] = []
        if let priority = bigTilePriority {
            await progress("Platziere große Kacheln mit Priorität...", 0, priority.placementCount * priority.largestTileCount)
            let specialSpans = spans.filter { $0 > 1 }.sorted(by: >).prefix(priority.largestTileCount)
            var placed = 0
            for span in specialSpans {
                let spanCandidates = candidates.filter { $0.span == span }.sorted {
                    if $0.gain != $1.gain { return $0.gain > $1.gain }
                    if $0.row != $1.row { return $0.row < $1.row }
                    return $0.col < $1.col
                }
                var spanPlaced = 0
                for tile in spanCandidates where spanPlaced < priority.placementCount {
                        var overlapsPriority = false
                        for row in tile.row..<(tile.row + tile.span) {
                            for col in tile.col..<(tile.col + tile.span) where covered[row * cols + col] {
                                overlapsPriority = true
                            }
                        }
                    guard !overlapsPriority else { continue }
                    result.append(tile)
                    for row in tile.row..<(tile.row + tile.span) {
                        for col in tile.col..<(tile.col + tile.span) { covered[row * cols + col] = true }
                    }
                    spanPlaced += 1
                    placed += 1
                }
            }
            await progress("Platziere große Kacheln mit Priorität...", placed,
                           priority.placementCount * priority.largestTileCount)
        }
        await progress("Optimiere übrige Kachelanordnung...", 0, 0)
        let remainingCandidates = candidates.filter { tile in
            var free = true
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) where covered[row * cols + col] { free = false }
            }
            return free
        }
        let selected = select(candidates: remainingCandidates, rows: rows, cols: cols)
        for tile in selected {
            var overlapsCovered = false
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) {
                    let index = row * cols + col
                    if covered[index] { overlapsCovered = true }
                }
            }
            guard !overlapsCovered else { continue }
            result.append(tile)
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) { covered[row * cols + col] = true }
            }
        }
        for index in covered.indices where !covered[index] {
            let id = baseMatches[index].sampleID
            result.append(DynamicTile(row: index / cols, col: index % cols, span: 1, assetID: id.assetID,
                                      sampleIndex: id.index, gain: 0))
            covered[index] = true
        }
        guard covered.allSatisfy({ $0 }) else { throw DynamicMosaicError.invalidTiling }
        return result
    }

    static func prefixSums(_ costs: [Double], rows: Int, cols: Int) -> [Double] {
        var prefix = [Double](repeating: 0, count: (rows + 1) * (cols + 1))
        for row in 0..<rows {
            for col in 0..<cols {
                let i = (row + 1) * (cols + 1) + col + 1
                prefix[i] = costs[row * cols + col] + prefix[i - 1] + prefix[i - cols - 1] - prefix[i - cols - 2]
            }
        }
        return prefix
    }

    static func baseline(_ prefix: [Double], row: Int, col: Int, span: Int, cols: Int) -> Double {
        let width = cols + 1
        return prefix[(row + span) * width + col + span] - prefix[row * width + col + span]
            - prefix[(row + span) * width + col] + prefix[row * width + col]
    }

    static func select(candidates: [DynamicTile], rows: Int, cols: Int) -> [DynamicTile] {
        var byCell = [[Int]](repeating: [], count: rows * cols)
        for (index, tile) in candidates.enumerated() {
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) {
                    byCell[row * cols + col].append(index)
                }
            }
        }
        var visited = [Bool](repeating: false, count: candidates.count)
        var selected: [DynamicTile] = []
        for start in candidates.indices where !visited[start] {
            visited[start] = true
            var queue = [start]
            var cursor = 0
            while cursor < queue.count {
                let tile = candidates[queue[cursor]]
                cursor += 1
                for row in tile.row..<(tile.row + tile.span) {
                    for col in tile.col..<(tile.col + tile.span) {
                        for neighbor in byCell[row * cols + col] where !visited[neighbor] {
                            visited[neighbor] = true
                            queue.append(neighbor)
                        }
                    }
                }
            }
            let component = queue.map { candidates[$0] }.sorted {
                if $0.gain != $1.gain { return $0.gain > $1.gain }
                if $0.row != $1.row { return $0.row < $1.row }
                if $0.col != $1.col { return $0.col < $1.col }
                return $0.span < $1.span
            }
            selected.append(contentsOf: component.count <= exactSolverClusterLimit
                ? exactSelection(component) : greedySelection(component, cols: cols))
        }
        return selected
    }

    static func exactSelection(_ tiles: [DynamicTile]) -> [DynamicTile] {
        var suffix = [Double](repeating: 0, count: tiles.count + 1)
        for i in tiles.indices.reversed() { suffix[i] = suffix[i + 1] + tiles[i].gain }
        var bestGain = 0.0
        var best: [DynamicTile] = []
        var current: [DynamicTile] = []
        func search(_ index: Int, _ gain: Double) {
            if gain + suffix[index] <= bestGain { return }
            if index == tiles.count {
                bestGain = gain
                best = current
                return
            }
            let tile = tiles[index]
            if !current.contains(where: { $0.overlaps(tile) }) {
                current.append(tile)
                search(index + 1, gain + tile.gain)
                current.removeLast()
            }
            search(index + 1, gain)
        }
        search(0, 0)
        return best
    }

    static func greedySelection(_ tiles: [DynamicTile], cols: Int) -> [DynamicTile] {
        func cellIndices(_ tile: DynamicTile) -> [Int] {
            (tile.row..<(tile.row + tile.span)).flatMap { row in
                (tile.col..<(tile.col + tile.span)).map { row * cols + $0 }
            }
        }
        let tileCells = tiles.map(cellIndices)
        var selected: [Int] = []
        var occupied: [Int: Int] = [:]
        for index in tiles.indices where tileCells[index].allSatisfy({ occupied[$0] == nil }) {
            selected.append(index)
            for cell in tileCells[index] { occupied[cell] = index }
        }
        var improved = true
        while improved {
            improved = false
            let selectedSet = Set(selected)
            for victim in selected {
                var replacements: [Int] = []
                var replacementCells = Set<Int>()
                for index in tiles.indices where !selectedSet.contains(index) {
                    guard tileCells[index].allSatisfy({ cell in
                        (occupied[cell] == nil || occupied[cell] == victim) && !replacementCells.contains(cell)
                    }) else { continue }
                    replacements.append(index)
                    replacementCells.formUnion(tileCells[index])
                }
                let gain = replacements.reduce(0.0) { $0 + tiles[$1].gain }
                if gain > tiles[victim].gain {
                    for cell in tileCells[victim] { occupied.removeValue(forKey: cell) }
                    for index in replacements {
                        for cell in tileCells[index] { occupied[cell] = index }
                    }
                    selected = selected.filter { $0 != victim } + replacements
                    improved = true
                    break
                }
            }
        }
        return selected.map { tiles[$0] }
    }

    static func render(tiles: [DynamicTile], images: [PhotoSampleID: CGImage], rows: Int, cols: Int, tileSize: Int) throws -> CGImage {
        let size = try MosaicOutput.dimensions(rows: rows, cols: cols, tileSize: tileSize)
        guard let context = CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw DynamicMosaicError.renderingFailed }
        for tile in tiles {
            guard let image = images[tile.sampleID] else { throw DynamicMosaicError.photoUnavailable }
            let rect = CGRect(
                x: tile.col * tileSize, y: (rows - tile.row - tile.span) * tileSize,
                width: tile.span * tileSize, height: tile.span * tileSize
            )
            let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale
            let height = CGFloat(image.height) * scale
            context.saveGState()
            context.clip(to: rect)
            context.draw(image, in: CGRect(
                x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height
            ))
            context.restoreGState()
        }
        guard let image = context.makeImage() else { throw DynamicMosaicError.renderingFailed }
        return image
    }
}
