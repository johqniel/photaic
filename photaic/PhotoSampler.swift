import CoreGraphics
import Foundation
import Photos

#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated enum PhotoSamplerMode: String, CaseIterable, Sendable {
    case standard
    case triple

    var sampleCount: Int { self == .standard ? 1 : 6 }
}

nonisolated struct PhotoSampleID: Hashable, Sendable {
    let assetID: String
    let index: Int
}

nonisolated enum PhotoSampler {
    static func cropRect(width: Int, height: Int, index: Int) -> CGRect? {
        guard width > 0, height > 0, (0..<6).contains(index) else { return nil }
        let cols = width > height ? 3 : 2
        let rows = width > height ? 2 : 3
        let side = min(width / cols, height / rows)
        guard side > 0 else { return nil }
        let col = index % cols
        let row = index / cols
        return CGRect(
            x: (width - side) * col / (cols - 1),
            y: (height - side) * row / (rows - 1),
            width: side, height: side
        )
    }

    static func sample(_ image: CGImage, mode: PhotoSamplerMode, index: Int, blackAndWhite: Bool = false) -> CGImage? {
        let cropped: CGImage?
        if mode == .standard {
            cropped = index == 0 ? image : nil
        } else if let rect = cropRect(width: image.width, height: image.height, index: index) {
            cropped = image.cropping(to: rect)
        } else {
            cropped = nil
        }
        guard let cropped else { return nil }
        return blackAndWhite ? grayscale(cropped) : cropped
    }

    static func grayscale(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    static func load(asset: PHAsset, mode: PhotoSamplerMode, sampleSize: Int, fast: Bool = false) -> CGImage? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = fast ? .fastFormat : .highQualityFormat
        options.isNetworkAccessAllowed = true
        let longest = max(asset.pixelWidth, asset.pixelHeight)
        let shortest = min(asset.pixelWidth, asset.pixelHeight)
        guard longest > 0, shortest > 0, sampleSize > 0 else { return nil }
        let requestSize: Int
        if mode == .triple {
            let cropSide = min(Double(shortest) / 2, Double(longest) / 3)
            requestSize = Int(min(Double(longest), ceil(Double(sampleSize) * Double(longest) / cropSide)))
        } else {
            requestSize = sampleSize
        }
        let targetSize = CGSize(width: requestSize, height: requestSize)
        var result: CGImage?
        PHImageManager.default().requestImage(
            for: asset, targetSize: targetSize, contentMode: mode == .standard ? .aspectFill : .aspectFit,
            options: options
        ) { image, _ in
            #if os(macOS)
            var rect = CGRect(origin: .zero, size: targetSize)
            result = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            #else
            if let image, image.imageOrientation != .up {
                let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                result = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: size))
                }.cgImage
            } else {
                result = image?.cgImage
            }
            #endif
        }
        return result
    }
}
