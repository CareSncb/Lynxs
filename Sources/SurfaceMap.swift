import CoreLocation
import MapKit
import SwiftUI

// MARK: - Carte des revêtements (asphalte, rugueux, pavés)
//
// L'accéléromètre de l'iPhone mesure les vibrations en roulant. On compare à la vibration
// « normale » de ce téléphone (apprise : bas du classement des mesures), ce qui marche que le
// téléphone soit au guidon ou dans la poche. Les cases de ~15 m sont partagées entre utilisateurs.

final class SurfaceMap: ObservableObject {
    static let shared = SurfaceMap()

    enum Kind: Int, Codable { case smooth = 0, rough = 1, cobbles = 2
        var label: String { ["Lisse", "Rugueux", "Pavés"][rawValue] }
        var color: Color { [Color.green, Theme.gold, Theme.ember][rawValue] }
    }

    @AppStorage("surfaceAutoPedals") var autoPedals = false
    @AppStorage("surfaceNormalPedals") var normalPedals = "medium"
    @Published private(set) var current: Kind?
    /// Case → [lisse, rugueux, pavés] (nombre de mesures)
    @Published private(set) var cells: [String: [Int]] = [:]
    @Published private(set) var shared: [String: Int] = [:]      // cases reçues des autres

    private var window: [Double] = []
    private var baseline: Double = UserDefaults.standard.double(forKey: "surfaceBaseline")
    private var baselineSamples: [Double] = []
    private var cobblesSince: Date?
    private var smoothSince: Date?
    private var pedalsSoftened = false
    private var dirtyTiles: Set<String> = []
    private var fetcher: MQTTFetcher?

    private let fileURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("revetements.json")

    init() {
        if let d = try? Data(contentsOf: fileURL), let c = try? JSONDecoder().decode([String: [Int]].self, from: d) { cells = c }
    }

    static func cell(_ c: CLLocationCoordinate2D) -> String {
        "\(Int((c.latitude * 7000).rounded()))_\(Int((c.longitude * 4500).rounded()))"
    }
    static func center(_ key: String) -> CLLocationCoordinate2D? {
        let p = key.split(separator: "_").compactMap { Double($0) }
        return p.count == 2 ? .init(latitude: p[0] / 7000, longitude: p[1] / 4500) : nil
    }
    static func tile(_ c: CLLocationCoordinate2D) -> String {
        "\(Int((c.latitude * 100).rounded(.down)))_\(Int((c.longitude * 100).rounded(.down)))"
    }

    private var code: String {
        let c = Leaderboard.shared.code.trimmingCharacters(in: .whitespaces).lowercased()
        return "surface:" + (c.isEmpty ? "lynxdash-communaute-be" : c)
    }
    private var base: String { "lynxdash/surface/\(LiveCrypto.channel(for: code))" }

    /// Accélération totale (en g) à 50 Hz, transmise par le détecteur de chocs.
    func accel(_ g: Double) {
        window.append(g)
        guard window.count >= 50 else { return }
        let mean = window.reduce(0, +) / Double(window.count)
        let sd = sqrt(window.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(window.count))
        window.removeAll(keepingCapacity: true)
        DispatchQueue.main.async { self.classify(sd) }
    }

    private var lastSpeed = 0.0
    func ingest(_ d: WheelData) { lastSpeed = abs(d.speed) }

    private func classify(_ sd: Double) {
        guard lastSpeed >= 8, BLEManager.shared.state == .connected else { current = nil; return }
        // Référence « route lisse » : 25e centile des mesures récentes
        baselineSamples.append(sd)
        if baselineSamples.count > 600 { baselineSamples.removeFirst(100) }
        if baselineSamples.count >= 60, baselineSamples.count % 30 == 0 {
            let sorted = baselineSamples.sorted()
            baseline = sorted[sorted.count / 4]
            UserDefaults.standard.set(baseline, forKey: "surfaceBaseline")
        }
        guard baseline > 0.002 else { return }
        let ratio = sd / baseline
        let kind: Kind = ratio > 3.5 ? .cobbles : (ratio > 1.9 ? .rough : .smooth)
        current = kind

        if let loc = TripRecorder.shared.lastLocation, Date().timeIntervalSince(loc.timestamp) < 3, loc.horizontalAccuracy < 20 {
            let k = Self.cell(loc.coordinate)
            var v = cells[k] ?? [0, 0, 0]
            v[kind.rawValue] += 1
            cells[k] = v
            dirtyTiles.insert(Self.tile(loc.coordinate))
        }
        autoPedals(kind)
    }

    private func autoPedals(_ kind: Kind) {
        guard autoPedals else { return }
        let now = Date()
        if kind == .cobbles {
            smoothSince = nil
            if cobblesSince == nil { cobblesSince = now }
            if !pedalsSoftened, let s = cobblesSince, now.timeIntervalSince(s) >= 4 {
                pedalsSoftened = true
                BLEManager.shared.setPedals(.soft)
                VoiceAnnouncer.shared.speak("Pavés, pédales souples")
            }
        } else {
            cobblesSince = nil
            if kind == .smooth {
                if smoothSince == nil { smoothSince = now }
                if pedalsSoftened, let s = smoothSince, now.timeIntervalSince(s) >= 15 {
                    pedalsSoftened = false
                    BLEManager.shared.setPedals(normalPedals == "hard" ? .hard : .medium)
                    VoiceAnnouncer.shared.speak("Route lisse, pédales normales")
                }
            }
        }
    }

    static func majority(_ v: [Int]) -> Kind {
        let i = v.indices.max { v[$0] < v[$1] } ?? 0
        return Kind(rawValue: i) ?? .smooth
    }

    /// À la déconnexion : sauvegarde et partage des cases parcourues.
    func wheelDisconnected() {
        if pedalsSoftened { pedalsSoftened = false }
        if let d = try? JSONEncoder().encode(cells) { try? d.write(to: fileURL, options: .atomic) }
        for tile in dirtyTiles {
            let mine = cells.filter { k, v in
                guard let c = Self.center(k) else { return false }
                return Self.tile(c) == tile && v.reduce(0, +) >= 2
            }.mapValues { Self.majority($0).rawValue }
            guard !mine.isEmpty, let json = try? JSONEncoder().encode(mine), let sealed = LiveCrypto.seal(json, code: code) else { continue }
            MQTTPublisher.shared.publish(topic: "\(base)/\(tile)/\(Leaderboard.shared.memberID)", payload: Data(sealed.utf8), retain: true) { _ in }
        }
        dirtyTiles.removeAll()
    }

    /// Récupère les cases partagées autour d'un point (zone d'environ 3 × 3 km).
    func fetchShared(around c: CLLocationCoordinate2D) {
        guard fetcher == nil else { return }
        let lat = Int((c.latitude * 100).rounded(.down)), lon = Int((c.longitude * 100).rounded(.down))
        var tiles: [String] = []
        for dy in -1...1 { for dx in -1...1 { tiles.append("\(lat + dy)_\(lon + dx)") } }
        let key = code
        var acc: [String: [Int]] = [:]
        func next(_ i: Int) {
            guard i < tiles.count else {
                fetcher = nil
                shared = acc.mapValues { Self.majority($0).rawValue }
                return
            }
            let f = MQTTFetcher()
            fetcher = f
            f.fetch(filter: "\(base)/\(tiles[i])/+", seconds: 2.5) { results, _ in
                for (_, payload) in results {
                    guard let text = String(data: payload, encoding: .utf8), let clear = Leaderboard.decrypt(text, code: key),
                          let m = try? JSONDecoder().decode([String: Int].self, from: clear) else { continue }
                    for (k, v) in m where (0...2).contains(v) {
                        var a = acc[k] ?? [0, 0, 0]; a[v] += 1; acc[k] = a
                    }
                }
                next(i + 1)
            }
        }
        next(0)
    }
}

struct SurfaceMapView: View {
    @ObservedObject private var map = SurfaceMap.shared
    @State private var position: MapCameraPosition = .userLocation(fallback: .region(
        MKCoordinateRegion(center: .init(latitude: 50.85, longitude: 4.35), span: .init(latitudeDelta: 0.03, longitudeDelta: 0.03))))
    @State private var center = CLLocationCoordinate2D(latitude: 50.85, longitude: 4.35)

    private var points: [(id: String, c: CLLocationCoordinate2D, kind: SurfaceMap.Kind)] {
        var all = map.shared.mapValues { SurfaceMap.Kind(rawValue: $0) ?? .smooth }
        for (k, v) in map.cells where v.reduce(0, +) >= 2 { all[k] = SurfaceMap.majority(v) }
        return all.compactMap { k, kind in
            guard kind != .smooth, let c = SurfaceMap.center(k),
                  abs(c.latitude - center.latitude) < 0.02, abs(c.longitude - center.longitude) < 0.03 else { return nil }
            return (k, c, kind)
        }.prefix(1500).map { $0 }
    }

    var body: some View {
        List {
            Section {
                Map(position: $position) {
                    UserAnnotation()
                    ForEach(points, id: \.id) { p in
                        MapCircle(center: p.c, radius: 9).foregroundStyle(p.kind.color.opacity(0.75))
                    }
                }
                .onMapCameraChange(frequency: .onEnd) { ctx in
                    center = ctx.region.center
                    map.fetchShared(around: ctx.region.center)
                }
                .frame(height: 340)
                .listRowInsets(EdgeInsets())
                HStack(spacing: 16) {
                    Label("Rugueux", systemImage: "circle.fill").foregroundStyle(Theme.gold)
                    Label("Pavés", systemImage: "circle.fill").foregroundStyle(Theme.ember)
                    if let c = map.current { Spacer(); Text("Ici : \(c.label)").bold() }
                }
                .font(.caption)
            } footer: {
                Text("Mesuré par les vibrations de l'iPhone pendant que tu roules (au guidon ou en poche), et partagé anonymement avec ton club, ou avec tous les utilisateurs si tu n'as pas de club.")
            }
            Section {
                Toggle("Pédales souples automatiques sur les pavés", isOn: $map.autoPedals)
                if map.autoPedals {
                    Picker("Pédales sur route lisse", selection: $map.normalPedals) {
                        Text("Moyennes").tag("medium")
                        Text("Dures").tag("hard")
                    }
                }
            } footer: {
                Text("Après 4 s de pavés, la roue passe en pédales souples ; après 15 s de route lisse, elle revient au réglage choisi. Une annonce vocale prévient à chaque changement. Teste d'abord à faible vitesse : certaines roues réagissent fort au changement de pédales.")
            }
        }
        .themedList()
        .navigationTitle("Revêtements")
        .onAppear { if let l = TripRecorder.shared.lastLocation { center = l.coordinate; map.fetchShared(around: l.coordinate) } }
    }
}
