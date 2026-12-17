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

struct photaicTests {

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
            basePixels: 8, batchLabel: "", progress: progress
        )
        let batches = try await DynamicMosaic.scoreBatch(
            cells: cells, rows: 1, cols: 2, spans: [1], features: [second], previous: firstBatch,
            basePixels: 8, batchLabel: "", progress: progress
        )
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
