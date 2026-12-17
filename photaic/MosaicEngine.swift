import Foundation
import Photos
import Combine
import CoreGraphics
import SwiftUI
import Accelerate

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// 1. Unsere Datenstruktur für ein Galerie-Bild
nonisolated struct ImageFeature: Sendable {
    let sampleID: PhotoSampleID
    let featureVector: [Float]
}

nonisolated struct PhotoScanSettings: Equatable, Sendable {
    let photoLimit: Int
    let sampler: PhotoSamplerMode
    let blackAndWhite: Bool
}

enum MosaicAlgorithm {
    case uniform
    case dynamic
}

class MosaicEngine: ObservableObject {

    @Published var statusText: String = "Bereit für die Analyse"
    @Published var isProcessing: Bool = false
    @Published var galleryFeatures: [ImageFeature] = [] // Hier speichern wir alle Vektoren
    @Published private(set) var scanSettings: PhotoScanSettings?
    @Published var mosaicImage: CGImage? = nil

    @Published var matchedTilesCount: Int = 0
    @Published var totalTilesCount: Int = 0

    nonisolated private static func isMainThread() -> Bool {
        Thread.isMainThread
    }

    func startAnalysis(settings: PhotoScanSettings) {
        guard settings.photoLimit > 0 else {
            statusText = "Bitte eine positive Anzahl von Fotos eingeben."
            return
        }
        isProcessing = true
        scanSettings = nil
        matchedTilesCount = 0
        totalTilesCount = 0
        statusText = "Frage Berechtigung ab..."
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"

        print("\n--- NEUER SCAN GESTARTET ---")
        print("DEBUG: [\(formatter.string(from: Date()))] startAnalysis aufgerufen. Main Thread? \(Thread.isMainThread)")

        Task {
            let preStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            print("DEBUG: [\(formatter.string(from: Date()))] Status VOR Anfrage: \(preStatus.rawValue)")

            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            print("DEBUG: [\(formatter.string(from: Date()))] Status NACH Anfrage: \(status.rawValue) (3 = Authorized)")

            guard status == .authorized || status == .limited else {
                await MainActor.run {
                    self.statusText = "Kein Zugriff auf Fotos!"
                    self.isProcessing = false
                }
                return
            }

            let (photoCount, skipped) = await scanGallery(settings: settings)

            await MainActor.run {
                self.scanSettings = photoCount > 0 ? settings : nil
                self.statusText = photoCount > 0
                    ? "Fertig! \(photoCount) Fotos, \(self.galleryFeatures.count) Ausschnitte analysiert." +
                        (skipped > 0 ? " \(skipped) Fotos konnten nicht geladen werden." : "")
                    : "Keine Fotos konnten analysiert werden."
                self.isProcessing = false
            }
        }
    }

    @concurrent
    private func scanGallery(settings: PhotoScanSettings) async -> (Int, Int) {
        await MainActor.run { self.statusText = "Lade Galerie-Daten..." }
        let fetchOptions = PHFetchOptions()
        fetchOptions.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        fetchOptions.fetchLimit = settings.photoLimit
        let assets = PHAsset.fetchAssets(with: .image, options: fetchOptions)
        var tempFeatures: [ImageFeature] = []
        var photoCount = 0
        var skipped = 0
        for i in 0..<assets.count {
            let asset = assets.object(at: i)
            let samples: [ImageFeature] = autoreleasepool {
                guard let image = PhotoSampler.load(asset: asset, mode: settings.sampler, sampleSize: 8, fast: true) else {
                    return []
                }
                return (0..<settings.sampler.sampleCount).compactMap { index in
                    guard let crop = PhotoSampler.sample(
                        image, mode: settings.sampler, index: index, blackAndWhite: settings.blackAndWhite
                    ) else { return nil }
                    let vector = Self.extractPixels(from: crop)
                    guard vector.count == 192 else { return nil }
                    return ImageFeature(sampleID: PhotoSampleID(assetID: asset.localIdentifier, index: index), featureVector: vector)
                }
            }
            if samples.count == settings.sampler.sampleCount {
                tempFeatures.append(contentsOf: samples)
                photoCount += 1
            } else {
                skipped += 1
            }
            if (i + 1).isMultiple(of: 10) || i + 1 == assets.count {
                await MainActor.run {
                    self.statusText = "Analysiere Fotos: \(i + 1) / \(assets.count)"
                    self.matchedTilesCount = i + 1
                    self.totalTilesCount = assets.count
                }
            }
        }
        let features = tempFeatures
        await MainActor.run {
            self.galleryFeatures = features
        }
        return (photoCount, skipped)
    }

    // 2. Extrahiert die RGB Werte aus einem kleinen Bild in ein Float-Array
    nonisolated private static func extractPixels(from cgImage: CGImage) -> [Float] {
        let width = 8
        let height = 8
        let bytesPerPixel = 4 // RGBA
        let bytesPerRow = bytesPerPixel * width

        // Leerer Speicherplatz für die Pixel
        var pixelData = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // Ein Zeichenbrett erstellen
        guard let context = CGContext(data: &pixelData,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return []
        }

        // Das Bild auf das winzige 8x8 Zeichenbrett zeichnen
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var featureVector: [Float] = []
        featureVector.reserveCapacity(width * height * 3) // Wir wollen nur RGB

        // Pixel auslesen und von 0-255 auf 0.0-1.0 normalisieren
        for i in stride(from: 0, to: pixelData.count, by: bytesPerPixel) {
            let r = Float(pixelData[i]) / 255.0
            let g = Float(pixelData[i+1]) / 255.0
            let b = Float(pixelData[i+2]) / 255.0

            featureVector.append(r)
            featureVector.append(g)
            featureVector.append(b)
        }

        return featureVector
    }

    // MARK: - 3. Mosaik-Erstellung starten (aus ContentView aufrufbar mit `Data` vom PhotosPicker)
    func generateMosaic(from targetImageData: Data, outputTileSize: Int = 64, algorithm: MosaicAlgorithm = .uniform,
                        minimumTileSize: Int = 32, maximumTileSize: Int = 256) {
        guard !galleryFeatures.isEmpty, let scanSettings else {
            statusText = "Bitte zuerst die Galerie analysieren!"
            return
        }

        guard let source = CGImageSourceCreateWithData(targetImageData as CFData, nil) else {
            statusText = "Zielbild konnte nicht geladen werden."
            return
        }
        let targetCGImage: CGImage?
        if algorithm == .dynamic {
            targetCGImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(DynamicMosaic.maximumCanvasPixels, maximumTileSize)
            ] as CFDictionary)
        } else {
            targetCGImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let targetCGImage else {
            statusText = "Zielbild konnte nicht geladen werden."
            return
        }

        isProcessing = true
        statusText = "Berechne Raster..."

        matchedTilesCount = 0
        totalTilesCount = 0

        Task {
            let matchingTarget: CGImage
            if scanSettings.blackAndWhite {
                guard let grayscaleTarget = await Task.detached(priority: .userInitiated, operation: {
                    PhotoSampler.grayscale(targetCGImage)
                }).value else {
                    self.statusText = "Das Zielbild konnte nicht in Schwarz-Weiß umgewandelt werden."
                    self.isProcessing = false
                    return
                }
                matchingTarget = grayscaleTarget
            } else {
                matchingTarget = targetCGImage
            }
            if algorithm == .dynamic {
                do {
                    let result = try await DynamicMosaic.build(
                        target: matchingTarget,
                        assetIDs: Array(Set(self.galleryFeatures.map(\.sampleID.assetID))),
                        sampler: scanSettings.sampler,
                        blackAndWhite: scanSettings.blackAndWhite,
                        minimumTileSize: minimumTileSize,
                        maximumTileSize: maximumTileSize,
                        outputTileSize: outputTileSize
                    ) { status, completed, total in
                        self.statusText = status
                        self.matchedTilesCount = completed
                        self.totalTilesCount = total
                    }
                    self.mosaicImage = result
                    self.statusText = "Dynamisches Mosaik fertig!"
                } catch {
                    self.statusText = "Fehler beim Erstellen des Mosaiks: \(error.localizedDescription)"
                }
                self.isProcessing = false
                return
            }
            if let finalCGImage = await buildMosaic(targetImage: matchingTarget,
                                                    analysis: self.galleryFeatures,
                                                    sampler: scanSettings.sampler,
                                                    blackAndWhite: scanSettings.blackAndWhite,
                                                    outputTileSize: outputTileSize) {
                await MainActor.run {
                    self.mosaicImage = finalCGImage
                    self.statusText = "Mosaik fertig! (\(self.totalTilesCount) Kacheln)"
                    self.isProcessing = false
                }
            } else {
                await MainActor.run {
                    self.statusText = "Fehler beim Erstellen des Mosaiks."
                    self.isProcessing = false
                }
            }
        }
    }

    // MARK: - 4. Die eigentliche buildMosaic Logik
    private func buildMosaic(targetImage: CGImage,
                               analysis: [ImageFeature],
                               sampler: PhotoSamplerMode,
                               blackAndWhite: Bool,
                               outputTileSize: Int = 64) async -> CGImage? {
          guard !analysis.isEmpty else { return nil }

          let analysisSize = 8
          let cols = targetImage.width / analysisSize
          let rows = targetImage.height / analysisSize
          let totalTiles = cols * rows

          guard cols > 0 && rows > 0 else { return nil }

          let matchingStart = CFAbsoluteTimeGetCurrent()
          print("MOSAIK: Zielbild \(targetImage.width)x\(targetImage.height), Raster \(cols)x\(rows), \(totalTiles) Kacheln, \(analysis.count) Vergleichsbilder.")

          await MainActor.run {
              self.totalTilesCount = totalTiles
              self.matchedTilesCount = 0
              self.statusText = "Suche passende Bilder: 0 / \(totalTiles) (Fortschritt pro Zeile)"
          }

          var gridMatches = [[PhotoSampleID?]](repeating: [PhotoSampleID?](repeating: nil, count: cols), count: rows)
          var uniqueAssetIDs = Set<PhotoSampleID>()
          var processedCount = 0
          var lastProgressLog = matchingStart

          print("MOSAIK: Starte \(rows) Aufgaben für das Matching.")
          await withTaskGroup(of: (Int, [PhotoSampleID?], Set<PhotoSampleID>).self) { group in
              for row in 0..<rows {
                  group.addTask {
                      let rowStart = CFAbsoluteTimeGetCurrent()
                      if row < 3 {
                          print("MOSAIK: Zeile \(row + 1) gestartet, Hauptthread: \(Self.isMainThread()).")
                      }
                      var rowMatches = [PhotoSampleID?](repeating: nil, count: cols)
                      var rowUniqueIDs = Set<PhotoSampleID>()

                      for col in 0..<cols {
                          if row == 0 && col == 0 {
                              print("MOSAIK: Erste Kachel: Bildausschnitt erstellen.")
                          }
                          let cellRect = CGRect(
                              x: col * analysisSize,
                              y: row * analysisSize,
                              width: analysisSize,
                              height: analysisSize
                          )

                          if let cellCGImage = targetImage.cropping(to: cellRect) {
                              if row == 0 && col == 0 {
                                  print("MOSAIK: Erste Kachel: Pixel extrahieren.")
                              }
                              let cellVector = Self.extractPixels(from: cellCGImage)
                              if row == 0 && col == 0 {
                                  print("MOSAIK: Erste Kachel: Vergleiche \(analysis.count) Bilder.")
                              }
                              if let bestID = Self.findBestMatch(for: cellVector, in: analysis) {
                                  rowMatches[col] = bestID
                                  rowUniqueIDs.insert(bestID)
                              }
                              if row == 0 && col == 0 {
                                  print("MOSAIK: Erste Kachel fertig nach \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - rowStart)) s.")
                              }
                          } else if row == 0 && col == 0 {
                              print("MOSAIK: Erste Kachel konnte nicht ausgeschnitten werden.")
                          }
                      }

                      if row < 3 {
                          print("MOSAIK: Zeile \(row + 1) fertig nach \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - rowStart)) s.")
                      }
                      return (row, rowMatches, rowUniqueIDs)
                  }
              }

              print("MOSAIK: Alle Aufgaben eingeplant; warte auf abgeschlossene Zeilen.")
              for await (row, rowMatches, rowUniqueIDs) in group {
                  gridMatches[row] = rowMatches
                  uniqueAssetIDs.formUnion(rowUniqueIDs)
                  processedCount += cols

                  let now = CFAbsoluteTimeGetCurrent()
                  if processedCount == cols || processedCount == totalTiles || now - lastProgressLog >= 5 {
                      print("MOSAIK: \(processedCount) / \(totalTiles) Kacheln zugeordnet nach \(String(format: "%.2f", now - matchingStart)) s.")
                      lastProgressLog = now
                  }
                  let current = processedCount
                  await MainActor.run {
                      self.matchedTilesCount = current
                      self.statusText = "Suche passende Bilder: \(current) / \(totalTiles) (Fortschritt pro Zeile)"
                  }
              }
          }

          // Phase 2: Einzigartige Kacheln in hoher Auflösung laden
          print("MOSAIK: Matching abgeschlossen. Lade \(uniqueAssetIDs.count) einzigartige Kachel-Bilder.")
          await MainActor.run {
              self.statusText = "Lade \(uniqueAssetIDs.count) einzigartige Kachel-Bilder..."
          }

          let tileImages = loadTileImages(
              for: Array(uniqueAssetIDs), tileSize: outputTileSize, sampler: sampler, blackAndWhite: blackAndWhite
          )

          // Phase 3: Gesamtbild zusammensetzen
          print("MOSAIK: \(tileImages.count) Kachel-Bilder geladen. Setze Mosaik zusammen.")
          await MainActor.run {
              self.statusText = "Setze Mosaik zusammen..."
          }

          let outputWidth = cols * outputTileSize
          let outputHeight = rows * outputTileSize
          let colorSpace = CGColorSpaceCreateDeviceRGB()

          guard let outputContext = CGContext(
              data: nil,
              width: outputWidth,
              height: outputHeight,
              bitsPerComponent: 8,
              bytesPerRow: 0,
              space: colorSpace,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
              return nil
          }

          for row in 0..<rows {
              for col in 0..<cols {
                  guard let assetID = gridMatches[row][col],
                        let tileCGImage = tileImages[assetID] else { return nil }

                  let flippedRow = (rows - 1) - row
                  let drawRect = CGRect(
                      x: col * outputTileSize,
                      y: flippedRow * outputTileSize,
                      width: outputTileSize,
                      height: outputTileSize
                  )

                  outputContext.draw(tileCGImage, in: drawRect)
              }
          }

          return outputContext.makeImage()
      }

    // MARK: - Hilfsfunktionen für Matching & Laden
    nonisolated private static func findBestMatch(for targetVector: [Float], in analysis: [ImageFeature]) -> PhotoSampleID? {
        var bestID: PhotoSampleID?
        var minDistance: Float = .infinity
        let count = vDSP_Length(targetVector.count)

        for feature in analysis {
            let candidate = feature.featureVector
            guard candidate.count == targetVector.count else { continue }

            // Hardware-beschleunigte SIMD-Distanzberechnung
            var distance: Float = 0
            vDSP_distancesq(targetVector, 1, candidate, 1, &distance, count)

            if distance < minDistance {
                minDistance = distance
                bestID = feature.sampleID
            }
        }

        return bestID
    }

    private func loadTileImages(for sampleIDs: [PhotoSampleID], tileSize: Int, sampler: PhotoSamplerMode,
                                blackAndWhite: Bool) -> [PhotoSampleID: CGImage] {
        var cache: [PhotoSampleID: CGImage] = [:]
        let grouped = Dictionary(grouping: sampleIDs, by: \.assetID)
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: Array(grouped.keys), options: nil)
        for i in 0..<fetchResult.count {
            let asset = fetchResult.object(at: i)
            autoreleasepool {
                guard let image = PhotoSampler.load(asset: asset, mode: sampler, sampleSize: tileSize),
                      let ids = grouped[asset.localIdentifier] else { return }
                for id in ids {
                    if let crop = PhotoSampler.sample(image, mode: sampler, index: id.index, blackAndWhite: blackAndWhite) {
                        cache[id] = crop
                    }
                }
            }
        }

        return cache
    }
}
