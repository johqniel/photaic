import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var engine = MosaicEngine()
    @State private var selectedItem: PhotosPickerItem? = nil
    @State private var selectedImage: Image? = nil
    @State private var selectedImageData: Data? = nil // Speichert die Bilddaten für buildMosaic
    @State private var exportDocument: MosaicDocument?
    @State private var isExporting = false
    @State private var exportError = ""
    @State private var showExportError = false
    @State private var algorithm: MosaicAlgorithm = .uniform
    @State private var photoLimit = 1000
    @State private var sampler = PhotoSamplerMode.standard
    @State private var blackAndWhite = false
    @State private var minimumTileSize = 32
    @State private var maximumTileSize = 256
    @State private var useEachPhotoOnce = false
    @State private var uniqueStrategy = UniqueAssignmentStrategy.ranked
    @State private var searchStride = 1
    @State private var biggestTileTypes = 1
    @State private var bigTilePlacements = 1
    @State private var increaseOutputResolution = false
    @State private var outputScaleFactor = 2

    private var scanSettings: PhotoScanSettings {
        PhotoScanSettings(photoLimit: photoLimit, sampler: sampler, blackAndWhite: blackAndWhite)
    }

    private var hasCurrentScan: Bool {
        engine.scanSettings == scanSettings && !engine.galleryFeatures.isEmpty
    }

    private var outputScale: Int {
        increaseOutputResolution ? outputScaleFactor : 1
    }

    private var availableBigTileTypes: Int {
        max(1, DynamicMosaic.availableSizes.filter {
            $0 >= minimumTileSize && $0 <= maximumTileSize
        }.filter { $0 > minimumTileSize }.count)
    }

    // Raster-Layout für unsere Preview-Bilder
    let columns = [GridItem(.adaptive(minimum: 70))]

    var body: some View {
        ScrollView {
            content
        }
    }

    private var content: some View {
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
                        .saturation(blackAndWhite ? 0 : 1)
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
            .disabled(engine.isProcessing)
            .onChange(of: selectedItem) { _, newValue in
                Task {
                    if let loadedImage = try? await newValue?.loadTransferable(type: Image.self) {
                        selectedImage = loadedImage
                    }
                    if let data = try? await newValue?.loadTransferable(type: Data.self) {
                        selectedImageData = data

                        // Falls die Galerie schon gescannt wurde, direkt Mosaik bauen
                        if hasCurrentScan {
                            engine.generateMosaic(from: data, outputScaleFactor: outputScale, algorithm: algorithm,
                                                  minimumTileSize: minimumTileSize, maximumTileSize: maximumTileSize,
                                                  uniqueStrategy: useEachPhotoOnce ? uniqueStrategy : nil,
                                                  searchStride: searchStride,
                                                  bigTilePriority: algorithm == .bigTilePriority
                                                    ? BigTilePriority(largestTileCount: biggestTileTypes,
                                                                      placementCount: bigTilePlacements) : nil)
                        }
                    }
                }
            }

            Text(engine.statusText)
                .foregroundColor(.secondary)

            Picker("Mosaik-Algorithmus", selection: $algorithm) {
                Text("Gleichmäßiges Raster").tag(MosaicAlgorithm.uniform)
                Text("Dynamische Größen").tag(MosaicAlgorithm.dynamic)
                Text("Große Kacheln priorisieren").tag(MosaicAlgorithm.bigTilePriority)
            }
            .disabled(engine.isProcessing)

            VStack {
                Toggle("Jedes Foto nur einmal verwenden", isOn: $useEachPhotoOnce)
                if useEachPhotoOnce {
                    Picker("Zuordnungsalgorithmus", selection: $uniqueStrategy) {
                        Text("Beste Kandidaten (Top 8)").tag(UniqueAssignmentStrategy.ranked)
                        Text("Direkte Zuordnung").tag(UniqueAssignmentStrategy.sequential)
                    }
                    Text("Verschiedene Ausschnitte desselben Fotos zählen als ein Foto.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .disabled(engine.isProcessing)

            VStack {
                Text("Anzahl Fotos")
                TextField("Anzahl Fotos", value: $photoLimit, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Picker("Sampler", selection: $sampler) {
                    Text("Standard").tag(PhotoSamplerMode.standard)
                    Text("Triple (6 Ausschnitte)").tag(PhotoSamplerMode.triple)
                }
                Toggle("Zielbild und Fotos in Schwarz-Weiß", isOn: $blackAndWhite)
            }
            .disabled(engine.isProcessing)
            if photoLimit <= 0 {
                Text("Bitte eine positive Anzahl Fotos eingeben.")
                    .font(.caption)
            }

            if algorithm == .dynamic || algorithm == .bigTilePriority {
                VStack {
                    Picker("Kleinste Kachel", selection: $minimumTileSize) {
                        ForEach(DynamicMosaic.availableSizes, id: \.self) { size in
                            Text("\(size) px").tag(size)
                        }
                    }
                    Picker("Größte Kachel", selection: $maximumTileSize) {
                        ForEach(DynamicMosaic.availableSizes, id: \.self) { size in
                            Text("\(size) px").tag(size)
                        }
                    }
                }
                .disabled(engine.isProcessing)
                .onChange(of: minimumTileSize) { _, value in
                    if value > maximumTileSize { maximumTileSize = value }
                    if biggestTileTypes > availableBigTileTypes { biggestTileTypes = availableBigTileTypes }
                }
                .onChange(of: maximumTileSize) { _, value in
                    if value < minimumTileSize { minimumTileSize = value }
                    if biggestTileTypes > availableBigTileTypes { biggestTileTypes = availableBigTileTypes }
                }
                if algorithm == .bigTilePriority {
                    VStack {
                        Picker("Anzahl der größten Kachelgrößen", selection: $biggestTileTypes) {
                            ForEach(1...availableBigTileTypes, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }
                        Stepper("Kacheln je Größe: \(bigTilePlacements)",
                                value: $bigTilePlacements, in: 1...100)
                        Text("Von der größten zur kleinsten Größe werden je \(bigTilePlacements) am besten passende Kacheln platziert. Danach läuft der normale Algorithmus auf den freien Zellen weiter.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .disabled(engine.isProcessing)
                }
                Text("Kachelgrößen beziehen sich auf Pixel des Originalbilds. Kleine Randstreifen werden bei Bedarf abgeschnitten; große Bilder benötigen mehr Zeit und Speicher.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if useEachPhotoOnce {
                    Picker("Suchschritt für größere Kacheln", selection: $searchStride) {
                        Text("1 Zelle").tag(1)
                        Text("2 Zellen (schneller)").tag(2)
                    }
                    .disabled(engine.isProcessing)
                }
            }

            VStack {
                Toggle("Höhere Ausgabeauflösung", isOn: $increaseOutputResolution)
                if increaseOutputResolution {
                    HStack {
                        Text("Auflösungsfaktor")
                        TextField("Faktor", value: $outputScaleFactor, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                    }
                    Text("Skaliert Breite und Höhe der Ausgabe. Eine Standardkachel hat 64 × 64 Pixel; Faktor 3 ergibt 192 × 192 Pixel. Höhere Faktoren benötigen deutlich mehr Speicher. Die Details hängen von der Auflösung der Fotos ab.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if outputScaleFactor <= 0 {
                        Text("Bitte einen positiven ganzzahligen Faktor eingeben.")
                            .font(.caption)
                    }
                }
            }
            .disabled(engine.isProcessing)

            if engine.scanSettings != nil && !hasCurrentScan {
                Text("Für die geänderten Foto-Einstellungen die Galerie erneut scannen.")
                    .font(.caption)
            }

            if engine.isProcessing {
                VStack(spacing: 4) {
                    let overall = min(max(engine.overallProgress, 0), 1)
                    Text("Gesamtfortschritt (geschätzt): \(Int(overall * 100))%")
                        .font(.caption)
                        .monospacedDigit()
                    ProgressView(value: overall)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 300)

                    if engine.totalTilesCount > 0 {
                        ProgressView(
                            value: Double(engine.matchedTilesCount),
                            total: Double(engine.totalTilesCount)
                        )
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 300)

                        let percent = Int((Double(engine.matchedTilesCount) / Double(engine.totalTilesCount)) * 100)
                        Text("Aktueller Schritt: \(engine.matchedTilesCount) von \(engine.totalTilesCount) (\(percent)%)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    } else {
                        ProgressView()
                    }
                }
                .padding(.horizontal)
            }
            
            // Action-Buttons nebeneinander oder untereinander
            HStack(spacing: 12) {
                Button(action: {
                    engine.startAnalysis(settings: scanSettings)
                }) {
                    Text(engine.isProcessing ? "Analysiere..." : "Galerie-Scan starten")
                        .padding()
                        .frame(maxWidth: 200)
                        .background(engine.isProcessing ? Color.gray : Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .disabled(engine.isProcessing || photoLimit <= 0)

                // Erscheint, sobald Bild gewählt UND Galerie analysiert wurde
                if let selectedImageData, hasCurrentScan {
                    Button(action: {
                        engine.generateMosaic(from: selectedImageData, outputScaleFactor: outputScale, algorithm: algorithm,
                                              minimumTileSize: minimumTileSize, maximumTileSize: maximumTileSize,
                                              uniqueStrategy: useEachPhotoOnce ? uniqueStrategy : nil,
                                              searchStride: searchStride,
                                              bigTilePriority: algorithm == .bigTilePriority
                                                ? BigTilePriority(largestTileCount: biggestTileTypes,
                                                                  placementCount: bigTilePlacements) : nil)
                    }) {
                        Text("Mosaik erstellen")
                            .padding()
                            .frame(maxWidth: 200)
                            .background(engine.isProcessing ? Color.gray : Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .disabled(engine.isProcessing || outputScale <= 0)
                }
            }

            // --- FERTIGES MOSAIK ---
            if let mosaic = engine.mosaicImage {
                Image(decorative: mosaic, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 350)
                    .cornerRadius(12)
                    .shadow(radius: 5)
                    .padding(.horizontal)

                Button("Mosaik als PNG exportieren") {
                    exportDocument = MosaicDocument(image: mosaic)
                    isExporting = true
                }
            }

            // --- DIE 8x8 VEKTOR-VORSCHAU ---
            if !engine.galleryFeatures.isEmpty {
                LazyVGrid(columns: columns, spacing: 15) {
                    ForEach(engine.galleryFeatures, id: \.sampleID) { feature in
                        FeaturePreviewView(feature: feature)
                    }
                }
                .padding()
            }
        }
        .frame(maxWidth: .infinity)
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: .png,
            defaultFilename: "Photaic-Mosaik"
        ) { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
                showExportError = true
            }
        }
        .alert("Export fehlgeschlagen", isPresented: $showExportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError)
        }
        .alert("Zu wenige Fotos", isPresented: Binding(
            get: { engine.photoWarning != nil },
            set: { if !$0 { engine.photoWarning = nil } }
        )) {
            Button("OK", role: .cancel) { engine.photoWarning = nil }
        } message: {
            Text(engine.photoWarning ?? "")
        }
    }
}

struct MosaicDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }

    let image: CGImage

    init(image: CGImage) {
        self.image = image
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.image = image
    }

    func pngData() throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try pngData())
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
