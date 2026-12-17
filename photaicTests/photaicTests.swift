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
            tiles: tiles, images: ["red": image(red: 1, blue: 0), "blue": image(red: 0, blue: 1)],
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
            tiles: tiles, images: ["red": redImage, "blue": blueImage], rows: 2, cols: 2, tileSize: 8
        )
        let output = try #require(DynamicMosaic.pixels(from: result, width: 16, height: 16))
        #expect(output[0] > 0.9 && output[2] < 0.1)
        let bottom = 15 * 16 * 3
        #expect(output[bottom] < 0.1 && output[bottom + 2] > 0.9)
    }
}
