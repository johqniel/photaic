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

}
