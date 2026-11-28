import CoreLocation
import MapKit
import SwiftUI

// MARK: - Feux rouges appris et meilleur itinéraire
//
// À partir des trajets enregistrés :
// 1. on repère les arrêts (vitesse < 1,5 km/h pendant au moins 8 s en plein trajet) ;
// 2. on regroupe ceux qui reviennent au même endroit (feux, stops, passages piétons) ;
// 3. on regroupe les trajets qui ont le même départ et la même arrivée, puis leurs
//    variantes d'itinéraire, et on compare le temps total et le temps perdu à l'arrêt.

struct LearnedStop: Identifiable {
    var id = UUID()
    var coordinate: CLLocationCoordinate2D
    var waits: [Double]          // secondes d'arrêt à chaque fois
    var passages: Int            // nombre de passages à cet endroit (arrêt ou non)
    var avgWait: Double { waits.reduce(0, +) / Double(max(1, waits.count)) }
    var stopRate: Double { Double(waits.count) / Double(max(1, passages)) }
    var lostPerPassage: Double { waits.reduce(0, +) / Double(max(1, passages)) }
}

struct RouteVariant: Identifiable {
    var id = UUID()
    var trips: [Trip]
    var cells: Set<String>
    var avgDuration: Double
    var avgStopTime: Double
    var avgStops: Double
    var avgKm: Double
    var label = ""               // rue caractéristique (géocodage)
    var labelPoint: CLLocationCoordinate2D?
}

struct RoutePair: Identifiable {
    var id = UUID()
    var from: CLLocationCoordinate2D
    var to: CLLocationCoordinate2D
    var variants: [RouteVariant]
    var fromName = ""
    var toName = ""
    var best: RouteVariant? { variants.min { $0.avgDuration < $1.avgDuration } }
    var gain: Double {
        guard variants.count > 1, let b = best else { return 0 }
        let usual = variants.max { $0.trips.count < $1.trips.count }!
        return usual.id == b.id ? 0 : usual.avgDuration - b.avgDuration
    }
}

enum StopLearning {
    struct Point { var c: CLLocationCoordinate2D; var t: Double; var speed: Double }

    static func points(_ trip: Trip) -> [Point] {
        trip.samples.compactMap { s in
            guard let la = s.lat, let lo = s.lon else { return nil }
            return Point(c: .init(latitude: la, longitude: lo), t: s.t, speed: s.speed)
        }
    }

    static func dist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dy = (a.latitude - b.latitude) * 111_000
        let dx = (a.longitude - b.longitude) * 111_000 * cos(a.latitude * .pi / 180)
        return sqrt(dx * dx + dy * dy)
    }

    /// Cellule de grille d'environ 120 m (signature d'itinéraire).
    static func cell(_ c: CLLocationCoordinate2D) -> String {
        "\(Int((c.latitude * 900).rounded()))_\(Int((c.longitude * 600).rounded()))"
    }

    /// Arrêts d'un trajet (hors départ et arrivée).
    static func stops(_ pts: [Point]) -> [(CLLocationCoordinate2D, Double)] {
        guard pts.count > 20 else { return [] }
        var out: [(CLLocationCoordinate2D, Double)] = []
        var startIdx: Int?
        let lastT = pts.last!.t
        for (i, p) in pts.enumerated() {
            if p.speed < 1.5 {
                if startIdx == nil { startIdx = i }
            } else if let s = startIdx {
                let d = p.t - pts[s].t
                // 8 s à 3 min, pas dans la première ni la dernière minute du trajet
                if d >= 8, d <= 180, pts[s].t > 60, p.t < lastT - 60 { out.append((pts[s].c, d)) }
                startIdx = nil
            }
        }
        return out
    }

    static func analyze(_ allTrips: [Trip]) -> (stops: [LearnedStop], pairs: [RoutePair]) {
        let trips = allTrips.filter { $0.distance >= 1 }.prefix(400)
        let tripPoints = trips.map { ($0, points($0)) }.filter { $0.1.count > 20 }

        // 1. Arrêts récurrents
        var clusters: [(c: CLLocationCoordinate2D, waits: [Double], tripIDs: Set<UUID>)] = []
        for (t, pts) in tripPoints {
            for (c, d) in stops(pts) {
                if let i = clusters.firstIndex(where: { dist($0.c, c) < 30 }) {
                    clusters[i].waits.append(d)
                    clusters[i].tripIDs.insert(t.id)
                } else {
                    clusters.append((c, [d], [t.id]))
                }
            }
        }
        var learned: [LearnedStop] = []
        for cl in clusters where cl.tripIDs.count >= 3 {
            // Passages : trajets qui passent à moins de 25 m
            let passages = tripPoints.filter { _, pts in pts.contains { dist($0.c, cl.c) < 25 } }.count
            learned.append(LearnedStop(coordinate: cl.c, waits: cl.waits, passages: max(passages, cl.tripIDs.count)))
        }
        learned.sort { $0.lostPerPassage > $1.lostPerPassage }

        // 2. Trajets avec même départ et même arrivée (à 250 m près)
        var groups: [(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, items: [(Trip, [Point])])] = []
        for (t, pts) in tripPoints {
            guard let a = pts.first?.c, let b = pts.last?.c, dist(a, b) > 500 else { continue }
            if let i = groups.firstIndex(where: { dist($0.from, a) < 250 && dist($0.to, b) < 250 }) {
                groups[i].items.append((t, pts))
            } else {
                groups.append((a, b, [(t, pts)]))
            }
        }

        var pairs: [RoutePair] = []
        for g in groups where g.items.count >= 3 {
            // 3. Variantes d'itinéraire (similarité des cellules traversées)
            var variants: [(cells: Set<String>, items: [(Trip, [Point])])] = []
            for item in g.items {
                let cells = Set(item.1.map { cell($0.c) })
                if let i = variants.firstIndex(where: { v in
                    let inter = Double(v.cells.intersection(cells).count)
                    let union = Double(v.cells.union(cells).count)
                    return union > 0 && inter / union > 0.55
                }) {
                    variants[i].items.append(item)
                    variants[i].cells.formUnion(cells)
                } else {
                    variants.append((cells, [item]))
                }
            }
            let rv: [RouteVariant] = variants.filter { $0.items.count >= 1 }.map { v in
                let n = Double(v.items.count)
                let durations = v.items.map { ($0.1.last!.t - $0.1.first!.t) }
                let st = v.items.map { stops($0.1) }
                return RouteVariant(trips: v.items.map(\.0), cells: v.cells,
                                    avgDuration: durations.reduce(0, +) / n,
                                    avgStopTime: st.map { $0.reduce(0) { $0 + $1.1 } }.reduce(0, +) / n,
                                    avgStops: Double(st.map(\.count).reduce(0, +)) / n,
                                    avgKm: v.items.map(\.0.distance).reduce(0, +) / n)
            }.sorted { $0.trips.count > $1.trips.count }
            // Point caractéristique de chaque variante : cellule absente des autres
            var labelled = rv
            for i in labelled.indices {
                let others = labelled.enumerated().filter { $0.offset != i }.reduce(Set<String>()) { $0.union($1.element.cells) }
                let own = labelled[i].cells.subtracting(others)
                if let pts = variants.first(where: { $0.cells == labelled[i].cells })?.items.first?.1,
                   let p = pts.first(where: { own.contains(cell($0.c)) }) ?? pts.dropFirst(pts.count / 2).first {
                    labelled[i].labelPoint = p.c
                }
            }
            pairs.append(RoutePair(from: g.from, to: g.to, variants: Array(labelled.prefix(4))))
        }
        pairs.sort { $0.variants.map(\.trips.count).reduce(0, +) > $1.variants.map(\.trips.count).reduce(0, +) }
        return (learned, Array(pairs.prefix(8)))
    }

    static func street(_ c: CLLocationCoordinate2D) async -> String {
        let p = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude),
                                                                preferredLocale: Locale(identifier: "fr_BE")).first
        return p?.thoroughfare ?? p?.name ?? p?.locality ?? "?"
    }

    static func fmt(_ s: Double) -> String {
        s >= 60 ? String(format: "%d min %02d", Int(s) / 60, Int(s) % 60) : String(format: "%.0f s", s)
    }

    /// Après chaque trajet : prévient (une fois par itinéraire) si une variante fait gagner du temps.
    static func checkAfterTrip() {
        let trips = TripStore.shared.trips
        DispatchQueue.global(qos: .utility).async {
            let pairs = analyze(trips).pairs
            for p in pairs where p.gain >= 90 {
                guard let best = p.best, best.trips.count >= 2, let pt = best.labelPoint else { continue }
                let key = "routeTip.\(cell(p.from)).\(cell(p.to))"
                guard !UserDefaults.standard.bool(forKey: key) else { continue }
                UserDefaults.standard.set(true, forKey: key)
                Task {
                    let via = await street(pt)
                    let a = await street(p.from), b = await street(p.to)
                    await MainActor.run {
                        SafetyMonitor.shared.notify(title: "Itinéraire plus rapide trouvé 🚦",
                                                    body: "De \(a) à \(b) : en passant par \(via), tu gagnes \(fmt(p.gain)) en moyenne (moins d'arrêts aux feux).")
                    }
                }
            }
        }
    }
}

struct StopLearningView: View {
    @State private var stops: [LearnedStop] = []
    @State private var pairs: [RoutePair] = []
    @State private var loading = true
    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        List {
            if loading {
                HStack { ProgressView(); Text("Analyse de tes trajets…") }
            } else if stops.isEmpty && pairs.isEmpty {
                Text("Il faut au moins 3 trajets avec GPS sur les mêmes rues pour repérer les feux et comparer les itinéraires.")
                    .foregroundStyle(.secondary)
            }
            if !stops.isEmpty {
                Section {
                    Map(position: $position) {
                        UserAnnotation()
                        ForEach(stops) { s in
                            Annotation("", coordinate: s.coordinate) {
                                Circle().fill(s.lostPerPassage > 30 ? Theme.ember : (s.lostPerPassage > 12 ? Theme.gold : .green))
                                    .frame(width: 10 + min(26, s.avgWait / 3), height: 10 + min(26, s.avgWait / 3))
                                    .overlay(Circle().stroke(.black.opacity(0.6), lineWidth: 1))
                            }
                        }
                    }
                    .frame(height: 280)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    Text("Plus le point est gros, plus l'attente est longue. Rouge : tu y perds plus de 30 s en moyenne à chaque passage.")
                }
                Section("Arrêts où tu perds le plus de temps") {
                    ForEach(stops.prefix(8)) { s in StopRow(stop: s) }
                }
            }
            ForEach(pairs) { p in PairSection(pair: p) }
            Section {
                Text("Calculé uniquement sur l'iPhone, à partir de tes trajets enregistrés. Plus tu roules sur les mêmes trajets, plus c'est précis.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .themedList()
        .navigationTitle("Feux et itinéraires")
        .task {
            let trips = TripStore.shared.trips
            let r = await Task.detached(priority: .userInitiated) { StopLearning.analyze(trips) }.value
            stops = r.stops
            pairs = r.pairs
            loading = false
        }
    }
}

private struct StopRow: View {
    var stop: LearnedStop
    @State private var name = "…"

    var body: some View {
        HStack {
            Image(systemName: "light.beacon.max.fill")
                .foregroundStyle(stop.lostPerPassage > 30 ? Theme.ember : (stop.lostPerPassage > 12 ? Theme.gold : .green))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline)
                Text("Arrêt \(Int(stop.stopRate * 100)) % des fois · attente moyenne \(StopLearning.fmt(stop.avgWait))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(StopLearning.fmt(stop.lostPerPassage)).font(.callout.bold().monospacedDigit())
        }
        .task { name = await StopLearning.street(stop.coordinate) }
    }
}

private struct PairSection: View {
    var pair: RoutePair
    @State private var from = "…"
    @State private var to = "…"
    @State private var labels: [UUID: String] = [:]

    var body: some View {
        Section {
            ForEach(pair.variants) { v in
                let isBest = pair.variants.count > 1 && v.id == pair.best?.id
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Par \(labels[v.id] ?? "…")").font(.subheadline.bold())
                        if isBest { Text("le plus rapide").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.25))).foregroundStyle(.green) }
                    }
                    Text("\(StopLearning.fmt(v.avgDuration)) en moyenne · \(String(format: "%.1f", v.avgKm)) km · \(v.trips.count) trajet(s)")
                        .font(.caption)
                    Text("\(String(format: "%.1f", v.avgStops)) arrêt(s) · \(StopLearning.fmt(v.avgStopTime)) perdues à l'arrêt")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if pair.gain >= 30 {
                Label("En prenant l'itinéraire le plus rapide, tu gagnes \(StopLearning.fmt(pair.gain)) par trajet.", systemImage: "hare.fill")
                    .font(.callout).foregroundStyle(.green)
            }
        } header: {
            Text("\(from) → \(to)")
        }
        .task {
            from = await StopLearning.street(pair.from)
            to = await StopLearning.street(pair.to)
            for v in pair.variants {
                if let p = v.labelPoint { labels[v.id] = await StopLearning.street(p) }
            }
        }
    }
}
