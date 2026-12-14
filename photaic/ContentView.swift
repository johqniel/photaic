import SwiftUI

struct ContentView: View {
    @StateObject private var engine = MosaicEngine()

    // Raster-Layout für unsere Preview-Bilder
    let columns = [GridItem(.adaptive(minimum: 70))]

    var body: some View {
        VStack(spacing: 20) {
            Text("Photaic")
                .font(.largeTitle)
                .bold()
                .padding(.top)

            Button(action: {
                engine.startAnalysis()
            }) {
              Text("Selbstportät auswählen")
                .padding()
                .frame(maxWidth: 200)
                .background()
                .foregroundColor(.white)
                .cornerRadius(10)
            }
            

            Text(engine.statusText)
                .foregroundColor(.secondary)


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

            // --- DIE NEUE VORSCHAU ---
            if !engine.galleryFeatures.isEmpty {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 15) {
                        // Wir zeigen die extrahierten Vektoren an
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
            // 8 Reihen
            ForEach(0..<8, id: \.self) { row in
                HStack(spacing: 0) {
                    // 8 Spalten pro Reihe
                    ForEach(0..<8, id: \.self) { col in
                        let index = (row * 8 + col) * 3

                        // Sicherheitscheck, ob wir genug Farben haben
                        if index + 2 < feature.featureVector.count {
                            let r = Double(feature.featureVector[index])
                            let g = Double(feature.featureVector[index+1])
                            let b = Double(feature.featureVector[index+2])

                            // Zeichne den einzelnen Pixel
                            Color(red: r, green: g, blue: b)
                                .frame(width: 8, height: 8) // Jeder Pixel ist 8x8 Punkte groß
                        }
                    }
                }
            }
        }
        // Ein kleiner Rand, damit man die Bilder besser voneinander trennen kann
        .border(Color.gray.opacity(0.3), width: 1)
    }
}

#Preview {
    ContentView()
}
