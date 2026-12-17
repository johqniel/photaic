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
    let gain: Double

    func overlaps(_ other: DynamicTile) -> Bool {
        col < other.col + other.span && other.col < col + span &&
        row < other.row + other.span && other.row < row + span
    }
}

nonisolated struct DynamicFeature: Sendable {
    let assetID: String
    let vectorsBySpan: [Int: [Float]]
}

nonisolated enum DynamicMosaicError: LocalizedError {
    case invalidImage
    case photoUnavailable
    case invalidFeatures
    case invalidTiling
    case renderingFailed

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "Das Zielbild konnte nicht verarbeitet werden."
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
    static let strideInCells = 1
    static let exactSolverClusterLimit = 25
    static let maximumCanvasPixels = 768

    typealias Progress = @MainActor @Sendable (String, Int, Int) -> Void

    @concurrent
    static func build(
        target: CGImage,
        assetIDs: [String],
        outputTileSize: Int,
        progress: @escaping Progress
    ) async throws -> CGImage {
        guard !assetIDs.isEmpty, outputTileSize > 0 else { throw DynamicMosaicError.invalidFeatures }
        let scale = min(1.0, Double(maximumCanvasPixels) / Double(max(target.width, target.height)))
        let cols = max(1, Int((Double(target.width) * scale / Double(baseCellPixels)).rounded()))
        let rows = max(1, Int((Double(target.height) * scale / Double(baseCellPixels)).rounded()))
        let width = cols * baseFeatureDim
        let height = rows * baseFeatureDim
        guard let targetPixels = pixels(from: target, width: width, height: height) else {
            throw DynamicMosaicError.invalidImage
        }
        let targetCells = cells(from: targetPixels, cols: cols, rows: rows, cellDim: baseFeatureDim)

        await progress("Berechne Bildmerkmale für mehrere Größen...", 0, assetIDs.count)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count == assetIDs.count else { throw DynamicMosaicError.photoUnavailable }
        var features: [DynamicFeature] = []
        features.reserveCapacity(assets.count)
        let maxDim = baseFeatureDim * (tileSpans.max() ?? 1)
        for index in 0..<assets.count {
            try Task.checkCancellation()
            let asset = assets.object(at: index)
            let feature = try autoreleasepool {
                guard let image = loadImage(asset: asset, size: maxDim) else {
                    throw DynamicMosaicError.photoUnavailable
                }
                var vectors: [Int: [Float]] = [:]
                for span in tileSpans {
                    let dim = baseFeatureDim * span
                    guard let rgb = pixels(from: image, width: dim, height: dim) else {
                        throw DynamicMosaicError.invalidFeatures
                    }
                    vectors[span] = cells(from: rgb, cols: span, rows: span, cellDim: baseFeatureDim).flatMap { $0 }
                }
                return DynamicFeature(assetID: asset.localIdentifier, vectorsBySpan: vectors)
            }
            features.append(feature)
            if (index + 1).isMultiple(of: 10) || index + 1 == assets.count {
                await progress("Berechne Bildmerkmale für mehrere Größen...", index + 1, assetIDs.count)
            }
        }

        let tiles = try await plan(cells: targetCells, rows: rows, cols: cols, features: features, progress: progress)
        await progress("Lade ausgewählte Bilder...", 0, 0)
        var maxSpans: [String: Int] = [:]
        for tile in tiles {
            maxSpans[tile.assetID] = max(maxSpans[tile.assetID] ?? 0, tile.span)
        }
        let selected = PHAsset.fetchAssets(withLocalIdentifiers: Array(maxSpans.keys), options: nil)
        guard selected.count == maxSpans.count else { throw DynamicMosaicError.photoUnavailable }
        var images: [String: CGImage] = [:]
        for index in 0..<selected.count {
            try Task.checkCancellation()
            let asset = selected.object(at: index)
            guard let span = maxSpans[asset.localIdentifier],
                  let image = loadImage(asset: asset, size: span * outputTileSize) else {
                throw DynamicMosaicError.photoUnavailable
            }
            images[asset.localIdentifier] = image
            if (index + 1).isMultiple(of: 10) || index + 1 == selected.count {
                await progress("Lade ausgewählte Bilder...", index + 1, selected.count)
            }
        }
        await progress("Setze dynamisches Mosaik zusammen...", 0, 0)
        return try render(tiles: tiles, images: images, rows: rows, cols: cols, tileSize: outputTileSize)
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

    static func bestMatch(_ vector: [Float], features: [DynamicFeature], span: Int) -> (String, Float)? {
        var best: (String, Float)?
        for feature in features {
            guard let candidate = feature.vectorsBySpan[span], candidate.count == vector.count else { continue }
            var distance: Float = 0
            vDSP_distancesq(vector, 1, candidate, 1, &distance, vDSP_Length(vector.count))
            if best.map({ distance < $0.1 }) ?? true {
                best = (feature.assetID, distance)
            }
        }
        return best
    }

    @concurrent
    static func plan(
        cells: [[Float]], rows: Int, cols: Int, features: [DynamicFeature],
        progress: @escaping Progress
    ) async throws -> [DynamicTile] {
        guard rows > 0, cols > 0, cells.count == rows * cols, !features.isEmpty else {
            throw DynamicMosaicError.invalidFeatures
        }
        await progress("Suche Basiskacheln...", 0, rows * cols)
        var baseIDs = [String](repeating: "", count: rows * cols)
        var baseCosts = [Double](repeating: 0, count: rows * cols)
        try await withThrowingTaskGroup(of: (Int, [(String, Float)]).self) { group in
            for row in 0..<rows {
                group.addTask {
                    try Task.checkCancellation()
                    var matches: [(String, Float)] = []
                    for col in 0..<cols {
                        guard let match = bestMatch(cells[row * cols + col], features: features, span: 1) else {
                            throw DynamicMosaicError.invalidFeatures
                        }
                        matches.append(match)
                    }
                    return (row, matches)
                }
            }
            var done = 0
            for try await (row, matches) in group {
                for col in 0..<cols {
                    baseIDs[row * cols + col] = matches[col].0
                    baseCosts[row * cols + col] = Double(matches[col].1)
                }
                done += cols
                await progress("Suche Basiskacheln...", done, rows * cols)
            }
        }
        let prefix = prefixSums(baseCosts, rows: rows, cols: cols)
        var candidates: [DynamicTile] = []
        for span in tileSpans where span > 1 && span <= rows && span <= cols {
            let origins = Array(stride(from: 0, through: rows - span, by: strideInCells))
            let columnOrigins = Array(stride(from: 0, through: cols - span, by: strideInCells))
            let count = origins.count * columnOrigins.count
            await progress("Suche Kacheln der Größe \(span)×\(span)...", 0, count)
            try await withThrowingTaskGroup(of: [DynamicTile].self) { group in
                for row in origins {
                    group.addTask {
                        try Task.checkCancellation()
                        var result: [DynamicTile] = []
                        for col in columnOrigins {
                            let target = vector(cells: cells, row: row, col: col, span: span, cols: cols)
                            guard let match = bestMatch(target, features: features, span: span) else {
                                throw DynamicMosaicError.invalidFeatures
                            }
                            let gain = baseline(prefix, row: row, col: col, span: span, cols: cols) - Double(match.1)
                            if gain > 0 {
                                result.append(DynamicTile(row: row, col: col, span: span, assetID: match.0, gain: gain))
                            }
                        }
                        return result
                    }
                }
                var done = 0
                for try await found in group {
                    candidates.append(contentsOf: found)
                    done += columnOrigins.count
                    await progress("Suche Kacheln der Größe \(span)×\(span)...", done, count)
                }
            }
        }
        await progress("Optimiere Kachelanordnung...", 0, 0)
        let selected = select(candidates: candidates, rows: rows, cols: cols)
        var covered = [Bool](repeating: false, count: rows * cols)
        for tile in selected {
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) {
                    let index = row * cols + col
                    guard !covered[index] else { throw DynamicMosaicError.invalidTiling }
                    covered[index] = true
                }
            }
        }
        var result = selected
        for index in covered.indices where !covered[index] {
            guard !baseIDs[index].isEmpty else { throw DynamicMosaicError.invalidTiling }
            result.append(DynamicTile(row: index / cols, col: index % cols, span: 1, assetID: baseIDs[index], gain: 0))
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

    static func loadImage(asset: PHAsset, size: Int) -> CGImage? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let targetSize = CGSize(width: size, height: size)
        var result: CGImage?
        PHImageManager.default().requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFill, options: options) { image, _ in
            #if os(macOS)
            var rect = CGRect(origin: .zero, size: targetSize)
            result = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            #else
            result = image?.cgImage
            #endif
        }
        return result
    }

    static func render(tiles: [DynamicTile], images: [String: CGImage], rows: Int, cols: Int, tileSize: Int) throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: cols * tileSize, height: rows * tileSize, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw DynamicMosaicError.renderingFailed }
        for tile in tiles {
            guard let image = images[tile.assetID] else { throw DynamicMosaicError.photoUnavailable }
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
