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
struct ImageFeature {
    let assetID: String // Die Apple-interne ID des Bildes
    let featureVector: [Float] // Unsere Farbwerte (z.B. 192 Werte für ein 8x8 Bild)
}

enum MosaicAlgorithm {
    case uniform
    case dynamic
}

class MosaicEngine: ObservableObject {

    @Published var statusText: String = "Bereit für die Analyse"
    @Published var isProcessing: Bool = false
    @Published var galleryFeatures: [ImageFeature] = [] // Hier speichern wir alle Vektoren
    @Published var mosaicImage: CGImage? = nil

    @Published var matchedTilesCount: Int = 0
    @Published var totalTilesCount: Int = 0

    nonisolated private static func isMainThread() -> Bool {
        Thread.isMainThread
    }

    func startAnalysis() {
        isProcessing = true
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

            await scanGallery()

            await MainActor.run {
                self.statusText = "Fertig! \(self.galleryFeatures.count) Bilder analysiert."
                self.isProcessing = false
            }
        }
    }

    private func scanGallery() async {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"

        await MainActor.run { self.statusText = "Lade Galerie-Daten..." }

        print("DEBUG: [\(formatter.string(from: Date()))] scanGallery gestartet. Main Thread? \(Thread.isMainThread)")

        // TEST 1: Gibt es überhaupt Alben? (Prüft die Datenbank-Verbindung generell)
        print("DEBUG: [\(formatter.string(from: Date()))] Teste Zugriff auf Smart Albums (System Mediathek)...")
        let smartAlbums = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .albumRegular, options: nil)
        print("DEBUG: [\(formatter.string(from: Date()))] Smart Albums gefunden: \(smartAlbums.count)")

        // TEST 2: Die harte Blockade messen
        print("DEBUG: [\(formatter.string(from: Date()))] Bereite fetchOptions für Assets vor...")
        let fetchOptions = PHFetchOptions()
        // Wir zwingen ihn, explizit überall zu suchen (Lokal, iCloud, iTunes Sync)
        fetchOptions.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]

        print("DEBUG: [\(formatter.string(from: Date()))] Rufe PHAsset.fetchAssets auf (Hier passiert der Timeout!)...")
        let startTime = CFAbsoluteTimeGetCurrent()

        let assets = PHAsset.fetchAssets(with: .image, options: fetchOptions)

        let timeElapsed = CFAbsoluteTimeGetCurrent() - startTime
        print("DEBUG: [\(formatter.string(from: Date()))] fetchAssets abgeschlossen!")
        print("DEBUG: ---> BENÖTIGTE ZEIT: \(String(format: "%.3f", timeElapsed)) Sekunden <---")
        print("DEBUG: ---> GEFUNDENE BILDER: \(assets.count) <---")

        if assets.count == 0 {
            print("DEBUG: [\(formatter.string(from: Date()))] ABBRUCH: Da 0 Bilder gefunden wurden, überspringen wir die Bild-Ladeschleife.")
            return
        }

        let manager = PHImageManager.default()
        let requestOptions = PHImageRequestOptions()
        requestOptions.isSynchronous = true
        requestOptions.deliveryMode = .fastFormat
        requestOptions.isNetworkAccessAllowed = true

        var tempFeatures: [ImageFeature] = []
        let targetSize = CGSize(width: 8, height: 8)
        let maxImagesToTest = min(assets.count, 1000)

        print("DEBUG: [\(formatter.string(from: Date()))] Starte Ladeschleife für \(maxImagesToTest) Bilder...")

        for i in 0..<maxImagesToTest {
            let asset = assets.object(at: i)
            let loopStartTime = CFAbsoluteTimeGetCurrent()

            autoreleasepool {
                _ = manager.requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFill, options: requestOptions) { image, info in

                    let imageLoadTime = CFAbsoluteTimeGetCurrent() - loopStartTime
                    print("DEBUG: [\(formatter.string(from: Date()))] Bild \(i) geladen in \(String(format: "%.3f", imageLoadTime))s. Info: \(String(describing: info))")

                    #if os(macOS)
                    var rect = CGRect(x: 0, y: 0, width: targetSize.width, height: targetSize.height)
                    let extractedCGImage = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                    #else
                    let extractedCGImage = image?.cgImage
                    #endif

                    if let cgImage = extractedCGImage {
                        let vector = self.extractPixels(from: cgImage)
                        let feature = ImageFeature(assetID: asset.localIdentifier, featureVector: vector)
                        tempFeatures.append(feature)
                    }
                }
            }
        }

        print("DEBUG: [\(formatter.string(from: Date()))] Schleife beendet. \(tempFeatures.count) Vektoren erstellt.")

        await MainActor.run {
            self.galleryFeatures = tempFeatures
        }
    }

    // 2. Extrahiert die RGB Werte aus einem kleinen Bild in ein Float-Array
    private func extractPixels(from cgImage: CGImage) -> [Float] {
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
    func generateMosaic(from targetImageData: Data, outputTileSize: Int = 64, algorithm: MosaicAlgorithm = .uniform) {
        guard !galleryFeatures.isEmpty else {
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
                kCGImageSourceThumbnailMaxPixelSize: DynamicMosaic.maximumCanvasPixels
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
            if algorithm == .dynamic {
                do {
                    let result = try await DynamicMosaic.build(
                        target: targetCGImage,
                        assetIDs: self.galleryFeatures.map(\.assetID),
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
            if let finalCGImage = await buildMosaic(targetImage: targetCGImage,
                                                    analysis: self.galleryFeatures,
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

          var gridMatches = [[String]](repeating: [String](repeating: "", count: cols), count: rows)
          var uniqueAssetIDs = Set<String>()
          var processedCount = 0
          var lastProgressLog = matchingStart

          print("MOSAIK: Starte \(rows) Aufgaben für das Matching.")
          await withTaskGroup(of: (Int, [String], Set<String>).self) { group in
              for row in 0..<rows {
                  group.addTask {
                      let rowStart = CFAbsoluteTimeGetCurrent()
                      if row < 3 {
                          print("MOSAIK: Zeile \(row + 1) gestartet, Hauptthread: \(Self.isMainThread()).")
                      }
                      var rowMatches = [String](repeating: "", count: cols)
                      var rowUniqueIDs = Set<String>()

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
                              let cellVector = self.extractPixels(from: cellCGImage)
                              if row == 0 && col == 0 {
                                  print("MOSAIK: Erste Kachel: Vergleiche \(analysis.count) Bilder.")
                              }
                              if let bestID = self.findBestMatch(for: cellVector, in: analysis) {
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

          let tileImages = loadTileImages(for: Array(uniqueAssetIDs), tileSize: outputTileSize)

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
                  let assetID = gridMatches[row][col]
                  guard let tileCGImage = tileImages[assetID] else { continue }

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
    private func findBestMatch(for targetVector: [Float], in analysis: [ImageFeature]) -> String? {
        var bestID: String?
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
                bestID = feature.assetID
            }
        }

        return bestID
    }

    private func loadTileImages(for assetIDs: [String], tileSize: Int) -> [String: CGImage] {
        var cache: [String: CGImage] = [:]
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)

        let manager = PHImageManager.default()
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        let cgSize = CGSize(width: tileSize, height: tileSize)

        for i in 0..<fetchResult.count {
            let asset = fetchResult.object(at: i)
            autoreleasepool {
                manager.requestImage(for: asset, targetSize: cgSize, contentMode: .aspectFill, options: options) { image, _ in
                    #if os(macOS)
                    var rect = CGRect(origin: .zero, size: cgSize)
                    if let cgImg = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                        cache[asset.localIdentifier] = cgImg
                    }
                    #else
                    if let cgImg = image?.cgImage {
                        cache[asset.localIdentifier] = cgImg
                    }
                    #endif
                }
            }
        }

        return cache
    }
}
