import AVFoundation
import MapKit
import Photos
import PhotosUI
import ReplayKit
import SwiftUI

// MARK: - Diffusion en direct avec télémétrie incrustée
//
// L'appli affiche la caméra arrière en plein écran avec la vitesse, la batterie, le PWM et la
// mini-carte par-dessus. La diffusion passe par la fonction « Diffuser l'écran » d'iOS vers une
// appli de streaming (YouTube, Twitch, Larix Screencaster…), choisie avec le bouton ⦿.

final class CameraFeed: NSObject, ObservableObject {
    let session = AVCaptureSession()
    @Published private(set) var denied = false

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                guard ok else { self.denied = true; return }
                DispatchQueue.global(qos: .userInitiated).async { self.configure() }
            }
        }
    }

    private func configure() {
        guard session.inputs.isEmpty else { session.startRunning(); return }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) {
            session.addInput(input)
        }
        session.commitConfiguration()
        session.startRunning()
    }

    func stop() { DispatchQueue.global().async { self.session.stopRunning() } }
}

private final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> UIView {
        let v = PreviewUIView()
        v.preview.session = session
        v.preview.videoGravity = .resizeAspectFill
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        v.showsMicrophoneButton = true
        (v.subviews.first { $0 is UIButton } as? UIButton)?.imageView?.tintColor = .white
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct LiveBroadcastView: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraFeed()
    @ObservedObject private var recorder = TripRecorder.shared
    @ObservedObject private var gauge = BatteryGauge.shared
    @State private var position: MapCameraPosition = .userLocation(followsHeading: true, fallback: .automatic)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if camera.denied {
                Text("Autorise la caméra dans Réglages → LynxDash.").foregroundStyle(.white)
            } else {
                CameraPreview(session: camera.session).ignoresSafeArea()
            }
            VStack {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(.red).frame(width: 10, height: 10)
                            Text("LIVE").font(.caption.weight(.black))
                        }
                        Text(Business.name).font(.caption2.bold()).foregroundStyle(Theme.brandGradient)
                    }
                    Spacer()
                    Map(position: $position) { UserAnnotation() }
                        .mapStyle(.standard(pointsOfInterest: .excludingAll))
                        .frame(width: 130, height: 130)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.4)))
                }
                Spacer()
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(String(format: "%.0f", abs(ble.data.speed)))
                            .font(.system(size: 96, weight: .black, design: .rounded)).monospacedDigit()
                        Text("km/h").font(.headline)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        hud("battery.75percent", String(format: "%.0f %%", gauge.percent ?? ble.data.batteryPercent))
                        if ble.data.hasPWM { hud("gauge.with.dots.needle.67percent", String(format: "PWM %.0f %%", ble.data.pwm)) }
                        hud("thermometer.medium", String(format: "%.0f °C", ble.data.temperature))
                        hud("road.lanes", String(format: "%.1f km", recorder.currentDistance))
                    }
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 6)
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.title2.bold()).frame(width: 52, height: 52)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Spacer()
                    VStack(spacing: 2) {
                        BroadcastButton().frame(width: 56, height: 56).background(.red.opacity(0.85), in: Circle())
                        Text("Diffuser").font(.caption2.bold())
                    }
                }
                .foregroundStyle(.white)
            }
            .padding()
        }
        .statusBarHidden()
        .onAppear {
            camera.start()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            camera.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func hud(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon).font(.headline.monospacedDigit())
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
    }
}

struct LiveSetupView: View {
    @State private var live = false

    var body: some View {
        List {
            Section {
                Button { live = true } label: { Label("Ouvrir la caméra de direct", systemImage: "video.fill").bold() }
            } footer: {
                Text("1. Installe une appli de diffusion qui accepte « Diffuser l'écran » : YouTube, Twitch ou Larix Screencaster (gratuite, vers YouTube, Facebook, Instagram via RTMP). 2. Ouvre la caméra de direct, touche « Diffuser » et choisis l'appli. 3. Fixe l'iPhone sur le torse, caméra vers l'avant. L'écran reste allumé pendant le direct.")
            }
        }
        .themedList()
        .navigationTitle("Direct vidéo")
        .fullScreenCover(isPresented: $live) { LiveBroadcastView() }
    }
}

// MARK: - Carte postale de trajet

enum Postcard {
    /// Fond de carte sombre avec le tracé.
    static func mapImage(_ trip: Trip, size: CGSize) async -> UIImage? {
        let coords = trip.coordinates
        guard coords.count > 1 else { return nil }
        let poly = MKPolyline(coordinates: coords, count: coords.count)
        let o = MKMapSnapshotter.Options()
        var rect = poly.boundingMapRect
        rect = rect.insetBy(dx: -rect.width * 0.18 - 400, dy: -rect.height * 0.18 - 400)
        o.mapRect = rect
        o.size = size
        o.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        o.pointOfInterestFilter = .excludingAll
        guard let snap = try? await MKMapSnapshotter(options: o).start() else { return nil }
        return UIGraphicsImageRenderer(size: size).image { ctx in
            snap.image.draw(at: .zero)
            let pts = coords.map { snap.point(for: $0) }
            let path = UIBezierPath()
            path.move(to: pts[0])
            pts.dropFirst().forEach { path.addLine(to: $0) }
            path.lineJoinStyle = .round; path.lineCapStyle = .round
            UIColor(red: 1, green: 0.55, blue: 0.1, alpha: 0.35).setStroke()
            path.lineWidth = 22; path.stroke()
            UIColor(red: 1, green: 0.42, blue: 0.08, alpha: 1).setStroke()
            path.lineWidth = 9; path.stroke()
            for (p, color) in [(pts.first!, UIColor.systemGreen), (pts.last!, UIColor.white)] {
                color.setFill()
                UIBezierPath(ovalIn: CGRect(x: p.x - 14, y: p.y - 14, width: 28, height: 28)).fill()
            }
            _ = ctx
        }
    }

    /// Première photo prise pendant le trajet (si l'accès aux photos est autorisé).
    static func photoDuringTrip(_ trip: Trip) async -> UIImage? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@ AND mediaType == %d",
                                     trip.start as NSDate, trip.end.addingTimeInterval(600) as NSDate, PHAssetMediaType.image.rawValue)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        guard let asset = PHAsset.fetchAssets(with: opts).firstObject else { return nil }
        return await withCheckedContinuation { c in
            let o = PHImageRequestOptions()
            o.deliveryMode = .highQualityFormat; o.isNetworkAccessAllowed = true; o.isSynchronous = false
            var resumed = false
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1200, height: 1200), contentMode: .aspectFill, options: o) { img, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !degraded, !resumed else { return }
                resumed = true
                c.resume(returning: img)
            }
        }
    }
}

struct PostcardCanvas: View {
    let trip: Trip
    let map: UIImage?
    let photo: UIImage?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.06, green: 0.05, blue: 0.05)
            VStack(spacing: 0) {
                if let map { Image(uiImage: map).resizable().scaledToFill().frame(width: 1080, height: photo == nil ? 1500 : 1000).clipped() }
                if let photo { Image(uiImage: photo).resizable().scaledToFill().frame(width: 1080, height: 500).clipped() }
                Spacer(minLength: 0)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.95)], startPoint: .top, endPoint: .bottom).frame(height: 760)
            VStack(alignment: .leading, spacing: 26) {
                Text(trip.start.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()).capitalized)
                    .font(.system(size: 38, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(String(format: "%.1f", trip.distance)).font(.system(size: 150, weight: .black, design: .rounded))
                    Text("km").font(.system(size: 60, weight: .bold))
                }
                .foregroundStyle(.white)
                HStack(spacing: 44) {
                    stat("clock.fill", durationText(trip.rideSeconds ?? trip.duration))
                    stat("speedometer", String(format: "%.0f km/h moy.", trip.avgSpeed))
                    if let t = trip.ambientTemp { stat("thermometer.sun.fill", String(format: "%.0f °C", t)) }
                }
                HStack(spacing: 44) {
                    stat("bolt.fill", trip.energyWh.map { String(format: "%.0f Wh", $0) } ?? String(format: "%.0f → %.0f %%", trip.batteryStart, trip.batteryEnd))
                    stat("leaf.fill", String(format: "%.1f kg CO₂ évités", trip.distance * 0.12))
                }
                HStack(spacing: 16) {
                    Image("Logo").resizable().scaledToFit().frame(height: 64)
                    Text(trip.wheelName).font(.system(size: 34, weight: .bold)).foregroundStyle(.white)
                    Spacer()
                    Text(Business.name).font(.system(size: 34, weight: .heavy)).foregroundStyle(Theme.brandGradient)
                }
            }
            .padding(70)
        }
        .frame(width: 1080, height: 1920)
    }

    private func stat(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon).font(.system(size: 38, weight: .bold)).foregroundStyle(.white)
    }

    private func durationText(_ s: TimeInterval) -> String {
        let m = Int(s) / 60
        return m >= 60 ? "\(m / 60) h \(String(format: "%02d", m % 60))" : "\(m) min"
    }
}

struct PostcardView: View {
    let trip: Trip
    @State private var image: UIImage?
    @State private var map: UIImage?
    @State private var photo: UIImage?
    @State private var picked: PhotosPickerItem?
    @State private var loading = true

    var body: some View {
        List {
            Section {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14))
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("Mon trajet", image: Image(uiImage: image))) {
                        Label("Partager (Instagram, WhatsApp…)", systemImage: "square.and.arrow.up").bold()
                    }
                } else if loading {
                    HStack { ProgressView(); Text("Création de la carte postale…") }
                }
                PhotosPicker(selection: $picked, matching: .images) {
                    Label(photo == nil ? "Ajouter une photo" : "Changer la photo", systemImage: "photo")
                }
                if photo != nil {
                    Button("Retirer la photo", role: .destructive) { photo = nil; render() }
                }
            } footer: {
                Text("La première photo prise pendant le trajet est ajoutée automatiquement si tu autorises l'accès aux photos.")
            }
        }
        .themedList()
        .navigationTitle("Carte postale")
        .task {
            map = await Postcard.mapImage(trip, size: CGSize(width: 1080, height: 1500))
            photo = await Postcard.photoDuringTrip(trip)
            render()
            loading = false
        }
        .onChange(of: picked) { _, item in
            Task {
                if let data = try? await item?.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                    photo = img
                    render()
                }
            }
        }
    }

    @MainActor
    private func render() {
        let r = ImageRenderer(content: PostcardCanvas(trip: trip, map: map, photo: photo))
        r.scale = 1
        image = r.uiImage
    }
}
