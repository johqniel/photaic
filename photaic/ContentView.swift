import SwiftUI
import PhotosUI

struct ContentView: View {
    @StateObject private var engine = MosaicEngine()
    @State private var selectedItem: PhotosPickerItem? = nil
    @State private var selectedImage: Image? = nil
    @State private var selectedImageData: Data? = nil // Speichert die Bilddaten für buildMosaic

    // Raster-Layout für unsere Preview-Bilder
    let columns = [GridItem(.adaptive(minimum: 70))]

    var body: some View {
        VStack(spacing: 20) {
            Text("Photaic")
                .font(.largeTitle)
                .bold()
                .padding(.top)

            PhotosPicker(
                selection: $selectedItem,
                matching: .images,
                photoLibrary: .shared()
            ) {
                if let selectedImage {
                    selectedImage
                        .resizable()
                        .scaledToFill()
                        .frame(width: 200, height: 200)
                        .clipped()
                        .cornerRadius(10)
                } else {
                    Text("Selbstporträt auswählen")
                        .padding()
                        .frame(maxWidth: 200)
                        .background(Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
            }
            .onChange(of: selectedItem) { _, newValue in
                Task {
                    if let loadedImage = try? await newValue?.loadTransferable(type: Image.self) {
                        selectedImage = loadedImage
                    }
                    if let data = try? await newValue?.loadTransferable(type: Data.self) {
                        selectedImageData = data

                        // Falls die Galerie schon gescannt wurde, direkt Mosaik bauen
                        if !engine.galleryFeatures.isEmpty {
                            engine.generateMosaic(from: data)
                        }
                    }
                }
            }

            Text(engine.statusText)
                .foregroundColor(.secondary)


            // Fortschrittsbalken während des Mosaik-Matchings
            if engine.isProcessing && engine.totalTilesCount > 0 {
                    VStack(spacing: 4) {
                        ProgressView(
                            value: Double(engine.matchedTilesCount),
                            total: Double(engine.totalTilesCount)
                        )
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 300)

                        let percent = Int((Double(engine.matchedTilesCount) / Double(engine.totalTilesCount)) * 100)
                        Text("\(engine.matchedTilesCount) von \(engine.totalTilesCount) Kacheln zugeordnet (\(percent)%)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit() // Verhindert Wackeln der Zahlen beim Hochzählen
                    }
                    .padding(.horizontal)
            }
            
            // Action-Buttons nebeneinander oder untereinander
            HStack(spacing: 12) {
                Button(action: {
                    engine.startAnalysis()
                }) {
                    Text(engine.isProcessing ? "Analysiere..." : "Galerie-Scan starten")
                        .padding()
                        .frame(maxWidth: 200)
                        .background(engine.isProcessing ? Color.gray : Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .disabled(engine.isProcessing)

                // Erscheint, sobald Bild gewählt UND Galerie analysiert wurde
                if let selectedImageData, !engine.galleryFeatures.isEmpty {
                    Button(action: {
                        engine.generateMosaic(from: selectedImageData)
                    }) {
                        Text("Mosaik erstellen")
                            .padding()
                            .frame(maxWidth: 200)
                            .background(engine.isProcessing ? Color.gray : Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .disabled(engine.isProcessing)
                }
            }

            // --- FERTIGES MOSAIK ---
            if let mosaic = engine.mosaicImage {
                mosaic
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 350)
                    .cornerRadius(12)
                    .shadow(radius: 5)
                    .padding(.horizontal)
            }

            // --- DIE 8x8 VEKTOR-VORSCHAU ---
            if !engine.galleryFeatures.isEmpty {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 15) {
                        ForEach(engine.galleryFeatures, id: \.assetID) { feature in
                            FeaturePreviewView(feature: feature)
                        }
                    }
                    .padding()
                }
            }

            Spacer()
        }
    }
}

struct FeaturePreviewView: View {
    let feature: ImageFeature

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<8, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { col in
                        let index = (row * 8 + col) * 3

                        if index + 2 < feature.featureVector.count {
                            let r = Double(feature.featureVector[index])
                            let g = Double(feature.featureVector[index+1])
                            let b = Double(feature.featureVector[index+2])

                            Color(red: r, green: g, blue: b)
                                .frame(width: 8, height: 8)
                        }
                    }
                }
            }
        }
        .border(Color.gray.opacity(0.3), width: 1)
    }
}

#Preview {
    ContentView()
}
