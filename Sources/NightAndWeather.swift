import CoreLocation
import MapKit
import SwiftUI
import UserNotifications

// MARK: - SOS lumineux après une chute (la nuit)

/// Le phare clignote en morse « SOS » (· · · — — — · · ·) pour qu'on te repère dans le noir.
final class LightSOS {
    static let shared = LightSOS()
    @AppStorage("lightSOS") var enabled = true
    private var running = false
    private var started = Date.distantPast

    func startIfDark() {
        let ble = BLEManager.shared
        guard enabled, !running, ble.state == .connected, ble.supportsLight,
              let l = TripRecorder.shared.lastLocation,
              SolarTimes.isDark(location: CLLocationLike(lat: l.coordinate.latitude, lon: l.coordinate.longitude)) else { return }
        running = true
        started = Date()
        loop()
    }

    func stop() {
        guard running else { return }
        running = false
        if BLEManager.shared.state == .connected { BLEManager.shared.setLight(.on) }
    }

    private func loop() {
        // Durées (s) : point 0,3 — trait 0,9 — espace entre signes 0,3 — entre lettres 0,9 — fin 2,1
        let dot = 0.3, dash = 0.9
        let marks: [Double] = [dot, dot, dot, dash, dash, dash, dot, dot, dot]
        var t = 0.0
        for (i, m) in marks.enumerated() {
            schedule(at: t, on: true)
            t += m
            schedule(at: t, on: false)
            t += (i == 2 || i == 5) ? 0.9 : 0.3
        }
        t += 1.8
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
            guard let self, self.running else { return }
            // 15 minutes maximum (batterie de la roue) ou roue déconnectée
            if Date().timeIntervalSince(self.started) > 900 || BLEManager.shared.state != .connected { self.stop(); return }
            self.loop()
        }
    }

    private func schedule(at t: Double, on: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
            guard self?.running == true else { return }
            BLEManager.shared.setLight(on ? .on : .off)
        }
    }
}

// MARK: - Itinéraire éclairé la nuit (OpenStreetMap « lit=yes »)

struct LitRoute: Identifiable {
    let id = UUID()
    var route: MKRoute
    var litShare: Double          // 0…1 de la longueur sur des rues éclairées
}

final class LitRouter: ObservableObject {
    @Published var routes: [LitRoute] = []
    @Published var busy = false
    @Published var error: String?

    func plan(to dest: MKMapItem) {
        guard let here = TripRecorder.shared.lastLocation else { error = "Position GPS indisponible"; return }
        busy = true; error = nil; routes = []
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: here.coordinate))
        req.destination = dest
        req.transportType = .walking
        req.requestsAlternateRoutes = true
        MKDirections(request: req).calculate { [weak self] resp, err in
            guard let self else { return }
            guard let rs = resp?.routes, !rs.isEmpty else {
                DispatchQueue.main.async { self.busy = false; self.error = "Pas d'itinéraire trouvé" }
                return
            }
            Task { await self.score(rs) }
        }
    }

    private func score(_ rs: [MKRoute]) async {
        // Zone qui couvre tous les itinéraires
        var rect = rs[0].polyline.boundingMapRect
        for r in rs.dropFirst() { rect = rect.union(r.polyline.boundingMapRect) }
        let ne = MKMapPoint(x: rect.maxX, y: rect.minY).coordinate, sw = MKMapPoint(x: rect.minX, y: rect.maxY).coordinate
        let bbox = "\(sw.latitude - 0.002),\(sw.longitude - 0.003),\(ne.latitude + 0.002),\(ne.longitude + 0.003)"
        let q = "[out:json][timeout:25];way[\"highway\"][\"lit\"](\(bbox));out geom tags;"
        var lit: [[CLLocationCoordinate2D]] = [], dark: [[CLLocationCoordinate2D]] = []
        var req = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.httpBody = ("data=" + (q.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")).data(using: .utf8)
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let els = obj["elements"] as? [[String: Any]] {
            for e in els {
                guard let tags = e["tags"] as? [String: String], let g = e["geometry"] as? [[String: Double]] else { continue }
                let pts = g.compactMap { p in p["lat"].flatMap { la in p["lon"].map { CLLocationCoordinate2D(latitude: la, longitude: $0) } } }
                guard pts.count >= 2 else { continue }
                if tags["lit"] == "no" { dark.append(pts) } else { lit.append(pts) }
            }
        }
        var out: [LitRoute] = []
        for r in rs {
            let n = r.polyline.pointCount
            let pts = r.polyline.points()
            var litM = 0.0, total = 0.0
            for i in stride(from: 1, to: n, by: 1) {
                let a = pts[i - 1].coordinate, b = pts[i].coordinate
                let seg = pts[i - 1].distance(to: pts[i])
                let mid = CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
                total += seg
                let nearLit = lit.contains { PedestrianZones.distanceToLine($0, mid) < 15 }
                let nearDark = dark.contains { PedestrianZones.distanceToLine($0, mid) < 15 }
                // Rue éclairée connue, ou rue non renseignée en ville (souvent éclairée) comptée à moitié
                if nearLit && !nearDark { litM += seg } else if !nearDark && !nearLit { litM += seg * 0.5 }
            }
            out.append(LitRoute(route: r, litShare: total > 0 ? litM / total : 0))
        }
        let sorted = out.sorted { ($0.litShare, -$0.route.distance) > ($1.litShare, -$1.route.distance) }
        await MainActor.run { self.routes = sorted; self.busy = false }
    }
}

struct LitRouteView: View {
    @StateObject private var router = LitRouter()
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var selected: LitRoute?

    var body: some View {
        List {
            Section {
                TextField("Où vas-tu ?", text: $query)
                    .onSubmit(search)
                ForEach(results, id: \.self) { item in
                    Button {
                        results = []
                        router.plan(to: item)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name ?? "?")
                            Text(item.placemark.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            if router.busy { HStack { ProgressView(); Text("Recherche des rues éclairées…") } }
            if let e = router.error { Text(e).foregroundStyle(Theme.ember) }
            if !router.routes.isEmpty {
                Section {
                    Map {
                        ForEach(router.routes) { r in
                            MapPolyline(r.route.polyline)
                                .stroke(r.id == (selected ?? router.routes.first)?.id ? Theme.gold : .gray.opacity(0.6),
                                        lineWidth: r.id == (selected ?? router.routes.first)?.id ? 6 : 3)
                        }
                        UserAnnotation()
                    }
                    .frame(height: 300)
                    .listRowInsets(EdgeInsets())
                    ForEach(router.routes) { r in
                        Button { selected = r } label: {
                            HStack {
                                Image(systemName: r.id == router.routes.first?.id ? "lightbulb.max.fill" : "lightbulb")
                                    .foregroundStyle(Theme.gold)
                                VStack(alignment: .leading) {
                                    Text(String(format: "%.0f %% éclairé", r.litShare * 100)).bold()
                                    Text(String(format: "%.1f km · %@", r.route.distance / 1000, r.route.name)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if r.id == router.routes.first?.id { Text("conseillé").font(.caption2.bold()).foregroundStyle(.green) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let r = selected ?? router.routes.first {
                    Section("Étapes") {
                        ForEach(Array(r.route.steps.enumerated()).filter { !$0.element.instructions.isEmpty }, id: \.offset) { _, s in
                            HStack {
                                Text(s.instructions).font(.callout)
                                Spacer()
                                Text(s.distance >= 1000 ? String(format: "%.1f km", s.distance / 1000) : String(format: "%.0f m", s.distance))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section {
                Text("Les itinéraires possibles sont comparés à l'éclairage public renseigné dans OpenStreetMap. Une rue non renseignée compte pour moitié. Garde ton phare allumé même sur un itinéraire éclairé.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .themedList()
        .navigationTitle("Itinéraire éclairé")
    }

    private func search() {
        let r = MKLocalSearch.Request()
        r.naturalLanguageQuery = query
        if let l = TripRecorder.shared.lastLocation {
            r.region = MKCoordinateRegion(center: l.coordinate, latitudinalMeters: 20000, longitudinalMeters: 20000)
        }
        MKLocalSearch(request: r).start { resp, _ in results = Array((resp?.mapItems ?? []).prefix(6)) }
    }
}

// MARK: - Tenue du jour et meilleur créneau

struct DayOutfit {
    var tMin: Double, tMax: Double, wind: Double, rainHours: [Int], bestWindow: (Int, Int)?
    var items: [String]
    var summary: String
}

enum Outfit {
    /// Prévisions horaires Open-Meteo (gratuit, sans clé) pour aujourd'hui, de 7 h à 21 h.
    static func forecast(at c: CLLocationCoordinate2D) async -> DayOutfit? {
        let s = "https://api.open-meteo.com/v1/forecast?latitude=\(c.latitude)&longitude=\(c.longitude)"
            + "&hourly=temperature_2m,apparent_temperature,precipitation_probability,wind_speed_10m&forecast_days=1&timezone=Europe%2FBrussels"
        guard let url = URL(string: s), let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let h = obj["hourly"] as? [String: Any],
              let temp = h["apparent_temperature"] as? [Double], let rain = h["precipitation_probability"] as? [Double],
              let wind = h["wind_speed_10m"] as? [Double], temp.count >= 22 else { return nil }
        let hours = Array(7...21)
        let tMin = hours.map { temp[$0] }.min() ?? 0, tMax = hours.map { temp[$0] }.max() ?? 0
        let wMax = hours.map { wind[$0] }.max() ?? 0
        let wet = hours.filter { rain[$0] >= 40 }
        // Plus long créneau sec (pluie < 20 %)
        var best: (Int, Int)?, run: Int?
        for hr in hours + [22] {
            let dry = hr <= 21 && rain[hr] < 20
            if dry { if run == nil { run = hr } } else if let s = run {
                if best == nil || hr - s > best!.1 - best!.0 { best = (s, hr) }
                run = nil
            }
        }
        // Le vent refroidit : chaque 10 km/h ≈ −1 °C ressenti en plus (en roulant à ~20 km/h)
        let feel = tMin - 2 - wMax / 10
        var items: [String] = []
        if feel < 0 { items += ["gants d'hiver", "tour de cou", "sous-casque ou bonnet fin", "veste chaude"] }
        else if feel < 7 { items += ["gants", "tour de cou", "veste chaude"] }
        else if feel < 14 { items += ["gants légers", "veste coupe-vent"] }
        else if tMax > 26 { items += ["vêtements respirants", "eau"] }
        else { items += ["veste légère"] }
        if !wet.isEmpty { items.append("veste et pantalon de pluie") }
        if wMax >= 35 { items.append("attention aux rafales") }
        items.append("protections (genouillères, poignets)")
        var sum = String(format: "%.0f à %.0f °C ressentis, vent jusqu'à %.0f km/h", tMin, tMax, wMax)
        if let f = wet.first { sum += ", pluie probable vers \(f) h" }
        return DayOutfit(tMin: tMin, tMax: tMax, wind: wMax, rainHours: wet, bestWindow: best, items: items, summary: sum)
    }

    /// Une fois par jour, entre 6 h et 10 h (à l'ouverture, avec une roue connectée ou en arrière-plan).
    static func morningCheck() {
        guard UserDefaults.standard.object(forKey: "outfitNotif") as? Bool ?? true else { return }
        let h = Calendar.current.component(.hour, from: Date())
        guard (6...10).contains(h) else { return }
        let today = Journal.monthKey(Date()) + "-\(Calendar.current.component(.day, from: Date()))"
        guard UserDefaults.standard.string(forKey: "outfitDay") != today else { return }
        let coord = ReturnHome.shared.home?.coordinate ?? TripRecorder.shared.lastLocation?.coordinate
        guard let c = coord else { return }
        UserDefaults.standard.set(today, forKey: "outfitDay")
        Task {
            guard let o = await forecast(at: c) else { return }
            var body = o.summary + ". À prévoir : " + o.items.joined(separator: ", ") + "."
            if let b = o.bestWindow, !o.rainHours.isEmpty { body += " Meilleur créneau sec : \(b.0) h – \(b.1) h." }
            await MainActor.run { SafetyMonitor.shared.notify(title: "🧤 Ta tenue du jour", body: body) }
        }
    }
}

struct OutfitView: View {
    @State private var outfit: DayOutfit?
    @State private var loading = true
    @AppStorage("outfitNotif") private var notif = true

    var body: some View {
        List {
            if loading { HStack { ProgressView(); Text("Météo du jour…") } }
            if let o = outfit {
                Section("Aujourd'hui") {
                    Text(o.summary)
                    if let b = o.bestWindow {
                        Label("Meilleur créneau sec : \(b.0) h – \(b.1) h", systemImage: "sun.max.fill").foregroundStyle(Theme.gold)
                    }
                }
                Section("À prévoir") {
                    ForEach(o.items, id: \.self) { Label($0, systemImage: "checkmark.circle") }
                }
            } else if !loading {
                Text("Météo indisponible (pas de position ou pas de réseau).").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Notification chaque matin", isOn: $notif)
            } footer: {
                Text("Envoyée une fois par jour, entre 6 h et 10 h, quand iOS laisse l'appli se réveiller (ou dès que tu l'ouvres). Météo : Open-Meteo, autour de ta maison.")
            }
        }
        .themedList()
        .navigationTitle("Tenue du jour")
        .task {
            if let c = ReturnHome.shared.home?.coordinate ?? TripRecorder.shared.lastLocation?.coordinate {
                outfit = await Outfit.forecast(at: c)
            }
            loading = false
        }
    }
}
