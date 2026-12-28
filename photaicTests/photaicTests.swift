//
//  photaicTests.swift
//  photaicTests
//
//  Created by nielo on 05.08.26.
//

import Testing
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Accelerate
@testable import photaic

@MainActor
private final class ScoreProgressLog {
    var entries: [(span: Int, completed: Int, total: Int)] = []
}

struct photaicTests {

    @Test func outputScaleValidatesFactorAndImageDimensions() throws {
        #expect(try MosaicOutput.tileSize(base: 8, factor: 1) == 8)
        #expect(try MosaicOutput.tileSize(base: 8, factor: 3) == 24)
        #expect(throws: MosaicOutputError.self) { try MosaicOutput.tileSize(base: 8, factor: 0) }
        #expect(throws: MosaicOutputError.self) { try MosaicOutput.tileSize(base: 8, factor: -1) }
        #expect(throws: MosaicOutputError.self) { try MosaicOutput.tileSize(base: 64, factor: Int.max) }
        #expect(throws: MosaicOutputError.self) { try MosaicOutput.dimensions(rows: 2, cols: Int.max, tileSize: 24) }
        #expect(throws: MosaicOutputError.self) { try MosaicOutput.dimensions(rows: Int.max / 8, cols: 1, tileSize: 4) }
        #expect(throws: MosaicOutputError.self) {
            try MosaicOutput.dimensions(rows: 1, cols: 1, tileSize: 24, maximumBytes: 24 * 24 * 4 - 1)
        }
        let fits = try MosaicOutput.dimensions(rows: 1, cols: 1, tileSize: 24, maximumBytes: 24 * 24 * 4)
        #expect(fits.width == 24 && fits.height == 24)
    }

    @Test func higherResolutionRendersAndExportsBothMosaicModes() async throws {
        let context = try #require(CGContext(
            data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 2, y: 2, width: 1, height: 1))
        let image = try #require(context.makeImage())
        let id = PhotoSampleID(assetID: "photo", index: 0)
        let size = try MosaicOutput.tileSize(base: 8, factor: 3)

        let uniform = try #require(await MosaicEngine.renderUniform(
            gridMatches: [[id, id]], tileImages: [id: image], rows: 1, cols: 2, outputTileSize: size
        ) { _, _ in })
        #expect(uniform.width == 48 && uniform.height == 24)

        let dynamic = try DynamicMosaic.render(
            tiles: [DynamicTile(row: 0, col: 0, span: 2, assetID: "photo", gain: 0)],
            images: [id: image], rows: 2, cols: 2, tileSize: size
        )
        #expect(dynamic.width == 48 && dynamic.height == 48)
        let pixels = try #require(DynamicMosaic.pixels(from: dynamic, width: 48, height: 48))
        #expect(stride(from: 0, to: pixels.count, by: 3).contains { pixels[$0] < 0.1 && pixels[$0 + 2] > 0.9 })

        let data = try MosaicDocument(image: uniform).pngData()
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let exported = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(exported.width == 48 && exported.height == 24)
    }

    @Test func dynamicGridUsesOriginalDimensions() {
        let grid = DynamicMosaic.gridSize(width: 1024, height: 1536, minimumTileSize: 32)
        #expect(grid.rows == 48)
        #expect(grid.cols == 32)
    }

    @Test func dynamicEightPixelCellsMatchOriginalPixels() throws {
        let width = 17
        let height = 19
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8((x * 13 + y * 7) % 256)
                bytes[i + 1] = UInt8((x * 3 + y * 11) % 256)
                bytes[i + 2] = UInt8((x * 19 + y * 5) % 256)
                bytes[i + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue |
                                                       CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let grid = DynamicMosaic.gridSize(width: width, height: height, minimumTileSize: 8)
        let cells = try DynamicMosaic.targetCells(from: image, rows: grid.rows, cols: grid.cols, minimumTileSize: 8)
        #expect(cells.count == 4)
        for row in 0..<grid.rows {
            for col in 0..<grid.cols {
                for y in 0..<8 {
                    for x in 0..<8 {
                        let source = ((1 + row * 8 + y) * width + col * 8 + x) * 4
                        let feature = (y * 8 + x) * 3
                        for channel in 0..<3 {
                            #expect(abs(cells[row * grid.cols + col][feature + channel] -
                                        Float(bytes[source + channel]) / 255) < 0.0001)
                        }
                    }
                }
            }
        }
    }

    @Test func dynamicTargetDecodingKeepsFullResolutionAndOrientation() async throws {
        let context = try #require(CGContext(
            data: nil, width: 801, height: 807, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let png = try MosaicDocument(image: image).pngData()
        let original = try await MosaicEngine.prepareTarget(from: png, algorithm: .dynamic, blackAndWhite: false)
        #expect(original.width == 801 && original.height == 807)

        let jpeg = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let rotated = try await MosaicEngine.prepareTarget(from: jpeg as Data, algorithm: .dynamic, blackAndWhite: false)
        #expect(rotated.width == 807 && rotated.height == 801)
    }

    @Test func dynamicRejectsTargetSmallerThanMinimumTile() async throws {
        let context = try #require(CGContext(
            data: nil, width: 7, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        do {
            _ = try await DynamicMosaic.build(
                target: image, assetIDs: ["photo"], sampler: .standard, blackAndWhite: false,
                uniqueStrategy: nil, searchStride: 1, minimumTileSize: 8, maximumTileSize: 8, outputTileSize: 64
            ) { _, _, _, _ in }
            Issue.record("Expected an image-smaller-than-tile error")
        } catch DynamicMosaicError.imageSmallerThanTile {
        }
    }

    @Test @MainActor func dynamicWorstCaseShortageStopsBeforeMatching() async throws {
        let context = try #require(CGContext(
            data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let ids = (0..<15).map { "photo\($0)" } + ["photo0"]
        for strategy in UniqueAssignmentStrategy.allCases {
            let log = ScoreProgressLog()
            do {
                _ = try await DynamicMosaic.build(
                    target: image, assetIDs: ids, sampler: .standard, blackAndWhite: false,
                    uniqueStrategy: strategy, searchStride: 1, minimumTileSize: 32, maximumTileSize: 64,
                    outputTileSize: 64
                ) { _, completed, total, _ in
                    log.entries.append((1, completed, total))
                }
                Issue.record("Expected an insufficient-photos error")
            } catch UniqueMosaicError.insufficientPhotosForWorstCase(let required, let available) {
                #expect(required == 16 && available == 15)
            }
            #expect(log.entries.isEmpty)
        }
    }

    @Test func uniqueRankingsMergeBatchesAndKeepOneSamplePerPhoto() async throws {
        let first = (0..<10).map {
            DynamicFeature(assetID: String(format: "photo%02d", $0), sampleIndex: 0, vectorsBySpan: [1: [1]])
        }
        let second = [
            DynamicFeature(assetID: "photo09", sampleIndex: 1, vectorsBySpan: [1: [0]]),
            DynamicFeature(assetID: "photo00", sampleIndex: 1, vectorsBySpan: [1: [1]])
        ]
        let initial = try await UniqueMosaic.scoreBatch(
            cells: [[0]], rows: 1, cols: 1, spans: [1], features: first, previous: [:],
            limit: 8, stride: 1, basePixels: 32, batchLabel: ""
        ) { _, _, _, _ in }
        let result = try await UniqueMosaic.scoreBatch(
            cells: [[0]], rows: 1, cols: 1, spans: [1], features: second, previous: initial,
            limit: 8, stride: 1, basePixels: 32, batchLabel: ""
        ) { _, _, _, _ in }
        let ranking = try #require(result[1]?.first)
        #expect(ranking.map(\.sampleID.assetID) == ["photo09", "photo00", "photo01", "photo02",
                                                   "photo03", "photo04", "photo05", "photo06"])
        #expect(ranking[0].sampleID.index == 1)
        #expect(ranking[1].sampleID.index == 0)
    }

    @Test func uniformUniqueStrategiesUseDistinctPhotosAndFallBackAfterTopEight() async throws {
        let context = try #require(CGContext(
            data: nil, width: 80, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 8))
        let image = try #require(context.makeImage())
        let crop = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: 8, height: 8)))
        let vector = MosaicEngine.extractPixels(from: crop)
        let analysis = (0..<10).flatMap { photo in
            (0..<2).map { sample in
                ImageFeature(sampleID: PhotoSampleID(assetID: String(format: "photo%02d", photo), index: sample),
                             featureVector: vector)
            }
        }
        for strategy in UniqueAssignmentStrategy.allCases {
            let grid = try await UniqueMosaic.uniformPlan(
                target: image, rows: 1, cols: 10, analysis: analysis, strategy: strategy
            ) { _, _, _, _ in }
            let selected = grid.flatMap { $0.compactMap { $0 } }
            #expect(selected.map(\.assetID) == (0..<10).map { String(format: "photo%02d", $0) })
            #expect(selected.allSatisfy { $0.index == 0 })

            do {
                _ = try await UniqueMosaic.uniformPlan(
                    target: image, rows: 1, cols: 10, analysis: Array(analysis.dropLast(2)), strategy: strategy
                ) { _, _, _, _ in }
                Issue.record("Expected an insufficient-photos error")
            } catch UniqueMosaicError.insufficientPhotos(let required, let available) {
                #expect(required == 10 && available == 9)
            }
        }
    }

    @Test func uniformUniqueStrategiesUseTheirSpecifiedCellOrder() async throws {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        context.setFillColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1)
        context.fill(CGRect(x: 8, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let analysis = [
            ImageFeature(sampleID: PhotoSampleID(assetID: "A", index: 0),
                         featureVector: Array(repeating: 0, count: 192)),
            ImageFeature(sampleID: PhotoSampleID(assetID: "B", index: 0),
                         featureVector: Array(repeating: 1, count: 192))
        ]
        let ranked = try await UniqueMosaic.uniformPlan(
            target: image, rows: 1, cols: 2, analysis: analysis, strategy: .ranked
        ) { _, _, _, _ in }
        let sequential = try await UniqueMosaic.uniformPlan(
            target: image, rows: 1, cols: 2, analysis: analysis, strategy: .sequential
        ) { _, _, _, _ in }
        #expect(ranked[0].compactMap { $0?.assetID } == ["B", "A"])
        #expect(sequential[0].compactMap { $0?.assetID } == ["A", "B"])
    }

    @Test func dynamicUniqueStrategiesCoverGridWithoutReusingPhotos() async throws {
        let a = DynamicMatch(sampleID: PhotoSampleID(assetID: "A", index: 0), sse: 0)
        let b = DynamicMatch(sampleID: PhotoSampleID(assetID: "B", index: 1), sse: 1)
        let base = DynamicMatch(sampleID: a.sampleID, sse: 1)
        let features = [
            DynamicFeature(assetID: "A", vectorsBySpan: [1: [1]]),
            DynamicFeature(assetID: "B", sampleIndex: 1, vectorsBySpan: [1: [2]])
        ]
        for strategy in UniqueAssignmentStrategy.allCases {
            for stride in [1, 2] {
                let options = strategy == .ranked ? [a, b] : [a]
                let large = stride == 1 ? [options, options, options] : [options, options]
                let tiles = try await UniqueMosaic.dynamicPlan(
                    cells: Array(repeating: [Float(0)], count: 8), rows: 2, cols: 4, spans: [1, 2],
                    matches: [1: Array(repeating: [base], count: 8), 2: large], baseFeatures: features,
                    photoCount: 2, strategy: strategy, stride: stride,
                    findAvailable: { _, _, used in used.contains("B") ? nil : b },
                    progress: { _, _, _, _ in }
                )
                #expect(tiles.count == 2)
                #expect(tiles.map(\.assetID) == ["A", "B"])
                #expect(tiles.map(\.col) == [0, 2])
                #expect(tiles.allSatisfy { $0.span == 2 && $0.gain > 0 })
            }
        }
    }

    @Test func dynamicUniqueBaseCellsFallBackAfterTopEight() async throws {
        let ids = (0..<9).map { String(format: "photo%02d", $0) }
        let features = ids.map { DynamicFeature(assetID: $0, vectorsBySpan: [1: [1]]) } + [
            DynamicFeature(assetID: ids[0], sampleIndex: 1, vectorsBySpan: [1: [1]])
        ]
        let base = ids.prefix(8).map { DynamicMatch(sampleID: PhotoSampleID(assetID: $0, index: 0), sse: 1) }
        let good = ids.prefix(8).enumerated().map {
            DynamicMatch(sampleID: PhotoSampleID(assetID: $0.element, index: 0), sse: $0.offset == 0 ? 0 : 4)
        }
        let poor = ids.prefix(8).map { DynamicMatch(sampleID: PhotoSampleID(assetID: $0, index: 0), sse: 4) }
        for strategy in UniqueAssignmentStrategy.allCases {
            let tiles = try await UniqueMosaic.dynamicPlan(
                cells: Array(repeating: [Float(0)], count: 12), rows: 2, cols: 6, spans: [1, 2],
                matches: [1: Array(repeating: base, count: 12), 2: [good, poor, poor, poor, poor]],
                baseFeatures: features, photoCount: 9, strategy: strategy, stride: 1,
                findAvailable: { _, _, _ in nil }, progress: { _, _, _, _ in }
            )
            #expect(tiles.count == 9)
            #expect(Set(tiles.map(\.assetID)) == Set(ids))
            #expect(tiles.filter { $0.span == 2 }.count == 1)
            #expect(tiles.reduce(0) { $0 + $1.span * $1.span } == 12)
        }
    }

    @Test func dynamicBigTilePriorityPreplacesLargestTilesBeforeRemainder() async throws {
        let base = DynamicMatch(sampleID: PhotoSampleID(assetID: "base", index: 0), sse: 10)
        let large = DynamicMatch(sampleID: PhotoSampleID(assetID: "large", index: 0), sse: 1)
        let tiles = try await DynamicMosaic.finishPlan(
            matches: [
                1: Array(repeating: base, count: 16),
                2: Array(repeating: large, count: 9),
                4: Array(repeating: large, count: 1)
            ],
            rows: 4, cols: 4, spans: [1, 2, 4],
            bigTilePriority: BigTilePriority(largestTileCount: 1, placementCount: 1)
        ) { _, _, _ in }
        let spanFour = tiles.filter { $0.span == 4 }
        #expect(spanFour.count == 1)
        #expect(spanFour[0].row == 0 && spanFour[0].col == 0)
        #expect(tiles.count == 1)
    }

    @Test func dynamicLargeTilesFallBackAfterTopEightAreUsed() async throws {
        let ids = (0..<9).map { String(format: "photo%02d", $0) }
        let options = ids.prefix(8).map { DynamicMatch(sampleID: PhotoSampleID(assetID: $0, index: 0), sse: 0) }
        let base = DynamicMatch(sampleID: options[0].sampleID, sse: 1)
        let fallback = DynamicMatch(sampleID: PhotoSampleID(assetID: ids[8], index: 0), sse: 2)
        let tiles = try await UniqueMosaic.dynamicPlan(
            cells: Array(repeating: [Float(0)], count: 36), rows: 2, cols: 18, spans: [1, 2],
            matches: [1: Array(repeating: [base], count: 36), 2: Array(repeating: options, count: 9)],
            baseFeatures: [], photoCount: 9, strategy: .ranked, stride: 2,
            findAvailable: { _, _, used in used.contains(fallback.sampleID.assetID) ? nil : fallback },
            progress: { _, _, _, _ in }
        )
        #expect(tiles.map(\.assetID) == ids)
        #expect(tiles.allSatisfy { $0.span == 2 && $0.gain > 0 })
    }

    @Test func dynamicUniqueRejectsNonImprovingAlternateAndReportsShortage() async throws {
        let a = DynamicMatch(sampleID: PhotoSampleID(assetID: "A", index: 0), sse: 0)
        let bad = DynamicMatch(sampleID: PhotoSampleID(assetID: "B", index: 0), sse: 4)
        let base = DynamicMatch(sampleID: a.sampleID, sse: 1)
        let features = [
            DynamicFeature(assetID: "A", vectorsBySpan: [1: [1]]),
            DynamicFeature(assetID: "B", vectorsBySpan: [1: [2]])
        ]
        for strategy in UniqueAssignmentStrategy.allCases {
            let options = strategy == .ranked ? [a, bad] : [a]
            do {
                _ = try await UniqueMosaic.dynamicPlan(
                    cells: Array(repeating: [Float(0)], count: 8), rows: 2, cols: 4, spans: [1, 2],
                    matches: [1: Array(repeating: [base], count: 8), 2: [options, options]],
                    baseFeatures: features, photoCount: 2, strategy: strategy, stride: 2,
                    findAvailable: { _, _, _ in bad }, progress: { _, _, _, _ in }
                )
                Issue.record("Expected an insufficient-photos error")
            } catch UniqueMosaicError.insufficientPhotos(let required, let available) {
                #expect(required == 5 && available == 2)
            }
        }
    }

    @Test func exportsMosaicAsFullSizePNG() throws {
        let context = try #require(CGContext(
            data: nil,
            width: 3,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
        let image = try #require(context.makeImage())

        let data = try MosaicDocument(image: image).pngData()
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        let exported = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(exported.width == 3)
        #expect(exported.height == 2)
    }

    @Test func multiScaleSSEIsAdditive() {
        let dim = 8
        let span = 4
        let valueCount = span * span * dim * dim * 3
        let target = (0..<valueCount).map { Float(($0 * 37 + 13) % 251) / 250 }
        let candidate = (0..<valueCount).map { Float(($0 * 73 + 19) % 251) / 250 }
        let targetCells = DynamicMosaic.cells(from: target, cols: span, rows: span, cellDim: dim)
        let candidateCells = DynamicMosaic.cells(from: candidate, cols: span, rows: span, cellDim: dim)

        for size in [2, 4] {
            let targetVector = DynamicMosaic.vector(cells: targetCells, row: 0, col: 0, span: size, cols: span)
            let candidateVector = DynamicMosaic.vector(cells: candidateCells, row: 0, col: 0, span: size, cols: span)
            var whole: Float = 0
            vDSP_distancesq(targetVector, 1, candidateVector, 1, &whole, vDSP_Length(targetVector.count))
            var parts: Float = 0
            for row in 0..<size {
                for col in 0..<size {
                    var distance: Float = 0
                    vDSP_distancesq(targetCells[row * span + col], 1, candidateCells[row * span + col], 1,
                                    &distance, vDSP_Length(dim * dim * 3))
                    parts += distance
                }
            }
            #expect(abs(whole - parts) < 0.0001)
        }
    }

    @Test func exactAndGreedySolversImproveOverSingleLargeGain() {
        let tiles = [
            DynamicTile(row: 1, col: 1, span: 2, assetID: "middle", gain: 5),
            DynamicTile(row: 0, col: 0, span: 2, assetID: "top", gain: 3),
            DynamicTile(row: 2, col: 2, span: 2, assetID: "bottom", gain: 3)
        ]
        for chosen in [DynamicMosaic.select(candidates: tiles, rows: 4, cols: 4),
                       DynamicMosaic.greedySelection(tiles, cols: 4)] {
            #expect(Set(chosen.map(\.assetID)) == Set(["top", "bottom"]))
        }
        let largeComponent = tiles + (0..<25).map { index in
            DynamicTile(row: 1, col: 1, span: 2, assetID: "extra\(index)", gain: 0.1)
        }
        let chosen = DynamicMosaic.select(candidates: largeComponent, rows: 4, cols: 4)
        #expect(Set(chosen.map(\.assetID)) == Set(["top", "bottom"]))
    }

    @Test func nonImprovingTilesArePruned() async throws {
        let feature = DynamicFeature(assetID: "photo", vectorsBySpan: [1: [0], 2: [1, 1, 1, 1]])
        let tiles = try await DynamicMosaic.plan(
            cells: [[0], [0], [0], [0]], rows: 2, cols: 2, features: [feature]
        ) { _, _, _ in }
        #expect(tiles.count == 4)
        #expect(tiles.allSatisfy { $0.span == 1 })
    }

    @Test func prefixSumReturnsOffsetWindowCost() {
        let costs = (1...16).map(Double.init)
        let prefix = DynamicMosaic.prefixSums(costs, rows: 4, cols: 4)
        #expect(DynamicMosaic.baseline(prefix, row: 1, col: 1, span: 2, cols: 4) == 34)
    }

    @Test func tileRangeUsesOnlySizesThatFit() {
        #expect(DynamicMosaic.spans(minimum: 16, maximum: 128, rows: 5, cols: 7) == [1, 2, 4])
        #expect(DynamicMosaic.spans(minimum: 8, maximum: 1024, rows: 128, cols: 128) == [1, 2, 4, 8, 16, 32, 64, 128])
        #expect(DynamicMosaic.spans(minimum: 512, maximum: 512, rows: 2, cols: 3) == [1])
    }

    @Test func overallProgressAccumulatesAcrossBatchesAndSizes() {
        let estimate = DynamicWorkEstimate(photoCount: 3, rows: 4, cols: 4, spans: [1, 2], stride: 1)
        let values = [
            estimate.features(batchStart: 0, completed: 0),
            estimate.features(batchStart: 0, completed: 2),
            estimate.scoring(batchStart: 0, batchSize: 2, span: 1, completed: 8, total: 16),
            estimate.scoring(batchStart: 0, batchSize: 2, span: 1, completed: 16, total: 16),
            estimate.scoring(batchStart: 0, batchSize: 2, span: 2, completed: 9, total: 9),
            estimate.features(batchStart: 2, completed: 0),
            estimate.features(batchStart: 2, completed: 1),
            estimate.scoring(batchStart: 2, batchSize: 1, span: 1, completed: 16, total: 16),
            estimate.scoring(batchStart: 2, batchSize: 1, span: 2, completed: 9, total: 9)
        ]
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 + 1e-12 })
        let nextSize = estimate.scoring(batchStart: 0, batchSize: 2, span: 2, completed: 0, total: 9)
        #expect(abs(values[3] - nextSize) < 1e-12)
        #expect(abs(values[4] - values[5]) < 1e-12)
        #expect(abs(values[0] - 0.05) < 1e-12)
        #expect(abs(values[values.count - 1] - 0.85) < 1e-12)
    }

    @Test @MainActor func scoringReportsEachScale() async throws {
        let log = ScoreProgressLog()
        let feature = DynamicFeature(assetID: "photo", vectorsBySpan: [1: [0], 2: [0, 0, 0, 0]])
        _ = try await DynamicMosaic.scoreBatch(
            cells: [[0], [0], [0], [0]], rows: 2, cols: 2, spans: [1, 2], features: [feature],
            previous: [:], basePixels: 8, batchLabel: ""
        ) { span, _, completed, total in
            log.entries.append((span, completed, total))
        }
        #expect(log.entries.contains { $0.span == 1 && $0.completed == 4 && $0.total == 4 })
        #expect(log.entries.contains { $0.span == 2 && $0.completed == 0 && $0.total == 1 })
        #expect(log.entries.last?.span == 2 && log.entries.last?.completed == 1)
    }

    @Test func tripleSamplerCropsPortraitAndLandscape() throws {
        for (width, height, columns, rows) in [(20, 30, 2, 3), (30, 20, 3, 2)] {
            let context = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            for row in 0..<rows {
                for col in 0..<columns {
                    let index = row * columns + col
                    context.setFillColor(red: CGFloat(index + 1) / 6, green: 0, blue: 0, alpha: 1)
                    context.fill(CGRect(x: col * 10, y: (rows - 1 - row) * 10, width: 10, height: 10))
                }
            }
            let image = try #require(context.makeImage())
            for index in 0..<6 {
                let crop = try #require(PhotoSampler.sample(image, mode: .triple, index: index))
                #expect(crop.width == 10 && crop.height == 10)
                let pixels = try #require(DynamicMosaic.pixels(from: crop, width: 1, height: 1))
                #expect(abs(pixels[0] - Float(index + 1) / 6) < 0.02)
            }
        }
        #expect(PhotoSampler.cropRect(width: 7, height: 13, index: 5) == CGRect(x: 4, y: 10, width: 3, height: 3))
        #expect(PhotoSampler.cropRect(width: 13, height: 7, index: 5) == CGRect(x: 10, y: 4, width: 3, height: 3))
        #expect(PhotoSampler.cropRect(width: 1, height: 1, index: 0) == nil)
    }

    @Test func blackAndWhiteIsAppliedToTheSelectedSample() throws {
        let context = try #require(CGContext(
            data: nil, width: 20, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 10, y: 20, width: 10, height: 10))
        let image = try #require(context.makeImage())

        for mode in [PhotoSamplerMode.standard, .triple] {
            let index = mode == .standard ? 0 : 1
            let color = try #require(PhotoSampler.sample(image, mode: mode, index: index))
            let gray = try #require(PhotoSampler.sample(image, mode: mode, index: index, blackAndWhite: true))
            #expect(gray.width == color.width && gray.height == color.height)
            let colorPixels = try #require(DynamicMosaic.pixels(from: color, width: 1, height: 1))
            let grayPixels = try #require(DynamicMosaic.pixels(from: gray, width: 1, height: 1))
            #expect(abs(colorPixels[0] - colorPixels[1]) > 0.1)
            #expect(abs(grayPixels[0] - grayPixels[1]) < 0.01)
            #expect(abs(grayPixels[1] - grayPixels[2]) < 0.01)
        }

        let grayTarget = try #require(PhotoSampler.grayscale(image))
        let graySample = try #require(PhotoSampler.sample(image, mode: .triple, index: 1, blackAndWhite: true))
        let targetCrop = try #require(PhotoSampler.sample(grayTarget, mode: .triple, index: 1))
        let targetPixels = try #require(DynamicMosaic.pixels(from: targetCrop, width: 1, height: 1))
        let samplePixels = try #require(DynamicMosaic.pixels(from: graySample, width: 1, height: 1))
        #expect(abs(targetPixels[0] - samplePixels[0]) < 0.01)
    }

    @Test func blackAndWhiteSamplesMatchAndRenderInGrayscale() async throws {
        let context = try #require(CGContext(
            data: nil, width: 20, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 10, y: 20, width: 10, height: 10))
        let image = try #require(context.makeImage())
        var features: [DynamicFeature] = []
        var images: [PhotoSampleID: CGImage] = [:]
        for index in 0..<6 {
            let crop = try #require(PhotoSampler.sample(image, mode: .triple, index: index, blackAndWhite: true))
            let vector = try #require(DynamicMosaic.pixels(from: crop, width: 8, height: 8))
            features.append(DynamicFeature(assetID: "photo", sampleIndex: index, vectorsBySpan: [1: vector]))
            images[PhotoSampleID(assetID: "photo", index: index)] = crop
        }
        let colorTarget = try #require(PhotoSampler.sample(image, mode: .triple, index: 1))
        let target = try #require(PhotoSampler.grayscale(colorTarget))
        let vector = try #require(DynamicMosaic.pixels(from: target, width: 8, height: 8))
        let tiles = try await DynamicMosaic.plan(cells: [vector], rows: 1, cols: 1, features: features) { _, _, _ in }
        #expect(tiles.count == 1 && tiles[0].sampleIndex == 1)
        let rendered = try DynamicMosaic.render(tiles: tiles, images: images, rows: 1, cols: 1, tileSize: 8)
        let pixels = try #require(DynamicMosaic.pixels(from: rendered, width: 1, height: 1))
        #expect(abs(pixels[0] - pixels[1]) < 0.01 && abs(pixels[1] - pixels[2]) < 0.01)
    }

    @Test func blackAndWhitePreservesTransparency() throws {
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = try #require(context.makeImage())
        let gray = try #require(PhotoSampler.grayscale(image))
        var pixel = [UInt8](repeating: 0, count: 4)
        let drew = pixel.withUnsafeMutableBytes { bytes in
            guard let output = CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            output.draw(gray, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        #expect(drew)
        #expect((126...129).contains(pixel[3]))
    }

    @Test func batchedMatchingKeepsCorrectPhotoSample() async throws {
        let first = DynamicFeature(assetID: "photo", sampleIndex: 0, vectorsBySpan: [1: [0]])
        let second = DynamicFeature(assetID: "photo", sampleIndex: 5, vectorsBySpan: [1: [1]])
        let cells: [[Float]] = [[0], [1]]
        let progress: DynamicMosaic.Progress = { _, _, _ in }
        let firstBatch = try await DynamicMosaic.scoreBatch(
            cells: cells, rows: 1, cols: 2, spans: [1], features: [first], previous: [:],
            basePixels: 8, batchLabel: ""
        ) { _, status, completed, total in progress(status, completed, total) }
        let batches = try await DynamicMosaic.scoreBatch(
            cells: cells, rows: 1, cols: 2, spans: [1], features: [second], previous: firstBatch,
            basePixels: 8, batchLabel: ""
        ) { _, status, completed, total in progress(status, completed, total) }
        let tiles = try await DynamicMosaic.finishPlan(matches: batches, rows: 1, cols: 2, spans: [1], progress: progress)
        #expect(tiles.map(\.sampleIndex) == [0, 5])
        #expect(tiles.allSatisfy { $0.assetID == "photo" })
    }

    @Test func matchingRendersSelectedCropOfSamePhoto() async throws {
        let context = try #require(CGContext(
            data: nil, width: 20, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for index in 0..<6 {
            context.setFillColor(red: CGFloat(index + 1) / 6, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: (index % 2) * 10, y: (2 - index / 2) * 10, width: 10, height: 10))
        }
        let image = try #require(context.makeImage())
        var features: [DynamicFeature] = []
        var images: [PhotoSampleID: CGImage] = [:]
        for index in 0..<6 {
            let crop = try #require(PhotoSampler.sample(image, mode: .triple, index: index))
            let vector = try #require(DynamicMosaic.pixels(from: crop, width: 8, height: 8))
            features.append(DynamicFeature(assetID: "photo", sampleIndex: index, vectorsBySpan: [1: vector]))
            images[PhotoSampleID(assetID: "photo", index: index)] = crop
        }
        let target = try #require(features[5].vectorsBySpan[1])
        let tiles = try await DynamicMosaic.plan(cells: [target], rows: 1, cols: 1, features: features) { _, _, _ in }
        #expect(tiles.count == 1 && tiles[0].sampleIndex == 5)
        let result = try DynamicMosaic.render(tiles: tiles, images: images, rows: 1, cols: 1, tileSize: 8)
        let pixels = try #require(DynamicMosaic.pixels(from: result, width: 1, height: 1))
        #expect(pixels[0] > 0.98)
    }

    @Test func dynamicPlanCoversEveryCellOnce() async throws {
        let cells: [[Float]] = [[0.5], [0.5], [0.5], [0.5], [0], [1], [0.5], [1], [0]]
        let feature = DynamicFeature(assetID: "photo", vectorsBySpan: [1: [0.5], 2: [0, 1, 1, 0]])
        let tiles = try await DynamicMosaic.plan(cells: cells, rows: 3, cols: 3, features: [feature]) { _, _, _ in }
        #expect(tiles.contains { $0.span == 2 && $0.row == 1 && $0.col == 1 })
        var counts = [Int](repeating: 0, count: 9)
        for tile in tiles {
            for row in tile.row..<(tile.row + tile.span) {
                for col in tile.col..<(tile.col + tile.span) {
                    counts[row * 3 + col] += 1
                }
            }
        }
        #expect(counts.allSatisfy { $0 == 1 })
    }

    @Test func renderingMatchesTopToBottomCellOrder() throws {
        func image(red: CGFloat, blue: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            return try #require(context.makeImage())
        }
        let tiles = [
            DynamicTile(row: 0, col: 0, span: 1, assetID: "red", gain: 0),
            DynamicTile(row: 1, col: 0, span: 1, assetID: "blue", gain: 0)
        ]
        let result = try DynamicMosaic.render(
            tiles: tiles, images: [
                PhotoSampleID(assetID: "red", index: 0): image(red: 1, blue: 0),
                PhotoSampleID(assetID: "blue", index: 0): image(red: 0, blue: 1)
            ],
            rows: 2, cols: 1, tileSize: 2
        )
        let pixels = try #require(DynamicMosaic.pixels(from: result, width: 2, height: 4))
        #expect(pixels[0] > 0.9 && pixels[2] < 0.1)
        let bottom = 3 * 2 * 3
        #expect(pixels[bottom] < 0.1 && pixels[bottom + 2] > 0.9)
    }

    @Test func uniformRenderingKeepsTileOrder() async throws {
        func image(red: CGFloat, blue: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            return try #require(context.makeImage())
        }
        let red = PhotoSampleID(assetID: "red", index: 0)
        let blue = PhotoSampleID(assetID: "blue", index: 0)
        let result = await MosaicEngine.renderUniform(
            gridMatches: [[red], [blue]], tileImages: [red: try image(red: 1, blue: 0), blue: try image(red: 0, blue: 1)],
            rows: 2, cols: 1, outputTileSize: 2
        ) { _, _ in }
        let rendered = try #require(result)
        #expect(rendered.width == 2 && rendered.height == 4)
        let pixels = try #require(DynamicMosaic.pixels(from: rendered, width: 2, height: 4))
        #expect(pixels[0] > 0.9 && pixels[2] < 0.1)
        let bottom = 3 * 2 * 3
        #expect(pixels[bottom] < 0.1 && pixels[bottom + 2] > 0.9)
    }

    @Test func syntheticMosaicMatchesAndRendersTarget() async throws {
        func image(top: CGColor, bottom: CGColor) throws -> CGImage {
            let context = try #require(CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(bottom)
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
            context.setFillColor(top)
            context.fill(CGRect(x: 0, y: 8, width: 16, height: 8))
            return try #require(context.makeImage())
        }
        let red = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        let blue = CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        let redImage = try image(top: red, bottom: red)
        let blueImage = try image(top: blue, bottom: blue)
        let target = try image(top: red, bottom: blue)

        func feature(_ image: CGImage, id: String) throws -> DynamicFeature {
            var vectors: [Int: [Float]] = [:]
            for span in [1, 2] {
                let pixels = try #require(DynamicMosaic.pixels(from: image, width: span * 8, height: span * 8))
                vectors[span] = DynamicMosaic.cells(from: pixels, cols: span, rows: span, cellDim: 8).flatMap { $0 }
            }
            return DynamicFeature(assetID: id, vectorsBySpan: vectors)
        }
        let targetPixels = try #require(DynamicMosaic.pixels(from: target, width: 16, height: 16))
        let cells = DynamicMosaic.cells(from: targetPixels, cols: 2, rows: 2, cellDim: 8)
        let tiles = try await DynamicMosaic.plan(
            cells: cells, rows: 2, cols: 2,
            features: [feature(redImage, id: "red"), feature(blueImage, id: "blue")]
        ) { _, _, _ in }
        let result = try DynamicMosaic.render(
            tiles: tiles, images: [
                PhotoSampleID(assetID: "red", index: 0): redImage,
                PhotoSampleID(assetID: "blue", index: 0): blueImage
            ], rows: 2, cols: 2, tileSize: 8
        )
        let output = try #require(DynamicMosaic.pixels(from: result, width: 16, height: 16))
        #expect(output[0] > 0.9 && output[2] < 0.1)
        let bottom = 15 * 16 * 3
        #expect(output[bottom] < 0.1 && output[bottom + 2] > 0.9)
    }
}
