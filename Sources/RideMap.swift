import MapKit
import SwiftUI

// MARK: - Carte de chaleur des trajets + radar de pluie

/// Radar de pluie RainViewer (gratuit, sans clé) : dernière image et prévision à 30 min.
final class RainRadar: ObservableObject {
    @Published private(set) var frames: [(time: Date, path: String)] = []
    @Published private(set) var host = "https://tilecache.rainviewer.com"
    @Published private(set) var error: String?

    func load() {
        guard let url = URL(string: "https://api.rainviewer.com/public/weather-maps.json") else { return }
        URLSession.shared.dataTask(with: url) { data, _, err in
            DispatchQueue.main.async {
                guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let radar = obj["radar"] as? [String: Any] else {
                    self.error = err == nil ? "Radar indisponible" : "Pas de connexion"
                    return
                }
                if let h = obj["host"] as? String { self.host = h }
                let past = (radar["past"] as? [[String: Any]]) ?? []
                let future = (radar["nowcast"] as? [[String: Any]]) ?? []
                self.frames = (past.suffix(3) + future).compactMap { f in
                    guard let t = f["time"] as? Double, let p = f["path"] as? String else { return nil }
                    return (Date(timeIntervalSince1970: t), p)
                }
            }
        }.resume()
    }
}

struct RideMapUIView: UIViewRepresentable {
    var lines: [[CLLocationCoordinate2D]]
    var rainPath: String?
    var rainHost: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.overrideUserInterfaceStyle = .dark
        map.pointOfInterestFilter = .excludingAll
        map.setRegion(MKCoordinateRegion(center: .init(latitude: 50.85, longitude: 4.35),
                                         span: .init(latitudeDelta: 0.15, longitudeDelta: 0.15)), animated: false)
        context.coordinator.zoomed = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        if c.lineCount != lines.count {
            map.removeOverlays(map.overlays.filter { $0 is MKPolyline })
            for l in lines where l.count > 1 { map.addOverlay(MKPolyline(coordinates: l, count: l.count), level: .aboveRoads) }
            c.lineCount = lines.count
            if !c.zoomed, let rect = map.overlays.filter({ $0 is MKPolyline }).map(\.boundingMapRect).reduce(MKMapRect?.none, { r, x in r?.union(x) ?? x }) {
                map.setVisibleMapRect(rect, edgePadding: .init(top: 30, left: 30, bottom: 30, right: 30), animated: false)
                c.zoomed = true
            }
        }
        if c.rainPath != rainPath {
            map.removeOverlays(map.overlays.filter { $0 is MKTileOverlay })
            if let p = rainPath {
                let o = MKTileOverlay(urlTemplate: "\(rainHost)\(p)/256/{z}/{x}/{y}/2/1_1.png")
                o.canReplaceMapContent = false
                o.maximumZ = 12
                map.addOverlay(o, level: .aboveLabels)
            }
            c.rainPath = rainPath
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lineCount = -1
        var rainPath: String?
        var zoomed = false

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? MKTileOverlay {
                let r = MKTileOverlayRenderer(tileOverlay: t)
                r.alpha = 0.65
                return r
            }
            if let l = overlay as? MKPolyline {
                // Traits semi-transparents : les rues souvent empruntées deviennent plus vives
                let r = MKPolylineRenderer(polyline: l)
                r.strokeColor = UIColor(red: 1, green: 0.45, blue: 0.1, alpha: 0.22)
                r.lineWidth = 4
                r.lineCap = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}

struct RideMapView: View {
    @ObservedObject private var store = TripStore.shared
    @StateObject private var rain = RainRadar()
    @State private var showRain = false
    @State private var frame = 0

    private var lines: [[CLLocationCoordinate2D]] {
        store.trips.prefix(300).map { t in
            t.samples.compactMap { s in
                guard let la = s.lat, let lo = s.lon else { return nil }
                return CLLocationCoordinate2D(latitude: la, longitude: lo)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            RideMapUIView(lines: lines,
                          rainPath: showRain && rain.frames.indices.contains(frame) ? rain.frames[frame].path : nil,
                          rainHost: rain.host)
                .ignoresSafeArea(edges: .bottom)
            VStack(spacing: 8) {
                Toggle("Radar de pluie", isOn: $showRain)
                    .onChange(of: showRain) { _, on in
                        if on && rain.frames.isEmpty { rain.load() }
                    }
                if showRain {
                    if let e = rain.error { Text(e).font(.caption).foregroundStyle(.secondary) }
                    if rain.frames.count > 1 {
                        Picker("Heure", selection: $frame) {
                            ForEach(rain.frames.indices, id: \.self) { i in
                                Text(rain.frames[i].time.formatted(date: .omitted, time: .shortened)
                                     + (rain.frames[i].time > Date() ? " ▸" : "")).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("▸ = prévision").font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Text("\(store.trips.count) trajets · les rues les plus empruntées sont les plus vives")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
        .navigationTitle("Carte des trajets")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: rain.frames.count) { _, n in
            // Par défaut, l'image la plus récente (pas la prévision)
            frame = max(0, rain.frames.lastIndex { $0.time <= Date() } ?? (n - 1))
        }
    }
}
