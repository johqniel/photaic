import Foundation
import Photos
import Combine
import CoreGraphics
import SwiftUI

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

class MosaicEngine: ObservableObject {

    @Published var statusText: String = "Bereit für die Analyse"
    @Published var isProcessing: Bool = false
    @Published var galleryFeatures: [ImageFeature] = [] // Hier speichern wir alle Vektoren
    @Published var mosaicImage: Image? = nil // Das fertige Mosaik für SwiftUI

    @Published var matchedTilesCount: Int = 0
    @Published var totalTilesCount: Int = 0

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
    func generateMosaic(from targetImageData: Data, outputTileSize: Int = 64) {
        guard !galleryFeatures.isEmpty else {
            statusText = "Bitte zuerst die Galerie analysieren!"
            return
        }

        guard let source = CGImageSourceCreateWithData(targetImageData as CFData, nil),
              let targetCGImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            statusText = "Zielbild konnte nicht geladen werden."
            return
        }

        isProcessing = true
        statusText = "Berechne Raster..."

        matchedTilesCount = 0
        totalTilesCount = 0

        Task {
            if let finalCGImage = await buildMosaic(targetImage: targetCGImage,
                                                    analysis: self.galleryFeatures,
                                                    outputTileSize: outputTileSize) {
                #if os(macOS)
                let nsImage = NSImage(cgImage: finalCGImage, size: NSSize(width: finalCGImage.width, height: finalCGImage.height))
                let swiftUIImage = Image(nsImage: nsImage)
                #else
                let uiImage = UIImage(cgImage: finalCGImage)
                let swiftUIImage = Image(uiImage: uiImage)
                #endif

                await MainActor.run {
                    self.mosaicImage = swiftUIImage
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

        // Jede Zelle im Zielbild entspricht der Analyse-Größe (8x8 Pixel)
        let analysisSize = 8
        let cols = targetImage.width / analysisSize
        let rows = targetImage.height / analysisSize
        let totalTiles = cols * rows



        guard cols > 0 && rows > 0 else { return nil }

        // Für die Progress bar:

        await MainActor.run{
          self.totalTilesCount = totalTiles
          self.matchedTilesCount = 0
          self.statusText = "Suche passende Bilder 0 / \(totalTiles)"
        }

        // 1. Für jede Grid-Zelle das beste Galerie-Bild (assetID) ermitteln
        var gridMatches = [[String]](repeating: [String](repeating: "", count: cols), count: rows)
        var uniqueAssetIDs = Set<String>()
        var processedCount = 0

        let updateStep = max(1,totalTiles / 100)

        for row in 0..<rows {
            for col in 0..<cols {
                let cellRect = CGRect(
                    x: col * analysisSize,
                    y: row * analysisSize,
                    width: analysisSize,
                    height: analysisSize
                )

                if let cellCGImage = targetImage.cropping(to: cellRect) {
                    let cellVector = extractPixels(from: cellCGImage)
                    if let bestID = findBestMatch(for: cellVector, in: analysis) {
                        gridMatches[row][col] = bestID
                        uniqueAssetIDs.insert(bestID)
                    }
                }

                // Process updates:

                processedCount += 1

              if processedCount % updateStep == 0 || processedCount == totalTiles {
                let current = processedCount
                await MainActor.run{
                  self.matchedTilesCount = current
                  self.statusText = "Suche passende Bilder: \(current) / \(totalTiles)"
                }
              }

            }
        }


        // Phase 2: Einzigartige Kacheln in hoher Auflösung laden
        await MainActor.run {
            self.statusText = "Lade \(uniqueAssetIDs.count) einzigartige Kachel-Bilder..."
        }

        // 2. Alle benötigten Galerie-Bilder einmalig in hoher Auflösung laden & cachen
        let tileImages = loadTileImages(for: Array(uniqueAssetIDs), tileSize: outputTileSize)

        // Phase 3: Gesamtbild zusammensetzen
        await MainActor.run {
            self.statusText = "Setze Mosaik zusammen..."
        }

        // 3. Neues Gesamtbild aus den Kacheln zusammensetzen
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

                // CoreGraphics hat den Ursprung (0,0) unten links -> Y-Achse umkehren,
                // damit das Bild nicht auf dem Kopf steht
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

        for feature in analysis {
            let candidate = feature.featureVector
            guard candidate.count == targetVector.count else { continue }

            // Quadratische euklidische Distanz über alle 192 RGB-Werte
            var distance: Float = 0
            for i in 0..<targetVector.count {
                let diff = targetVector[i] - candidate[i]
                distance += diff * diff
                // Abbruch-Optimierung, falls bereits schlechter als der bisherige Bestwert
                if distance >= minDistance { break }
            }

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
