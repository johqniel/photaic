import Foundation
import Photos
import Combine
import CoreGraphics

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
}
