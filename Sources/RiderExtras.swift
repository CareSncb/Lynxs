import AVFoundation
import CoreImage
import MapKit
import Photos
import PhotosUI
import SwiftUI
import UserNotifications

// MARK: - Bouton panique

final class Panic: ObservableObject {
    static let shared = Panic()
    @Published private(set) var active = false

    /// Sirène forte, phare stroboscopique, position en direct et alerte aux proches.
    func trigger() {
        guard !active else { return }
        active = true
        let s = SafetyMonitor.shared
        s.startSiren(seconds: 60)
        LightSOS.shared.strobe(seconds: 60)
        TripRecorder.shared.requestOneShotLocation()
        if !LiveShare.shared.active { LiveShare.shared.start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.alert() }
        PhoneWatchBridge.shared.sendAlert("🚨 Alerte panique envoyée")
    }

    func stop() {
        active = false
        SafetyMonitor.shared.stopSiren()
        LightSOS.shared.stop()
    }

    private func alert() {
        var text = "🚨 ALERTE de \(Leaderboard.shared.myName.isEmpty ? "ton proche" : Leaderboard.shared.myName) en gyroroue : j'ai besoin d'aide."
        if let loc = TripRecorder.shared.lastLocation {
            text += String(format: " Position : https://maps.apple.com/?ll=%.5f,%.5f&q=Alerte", loc.coordinate.latitude, loc.coordinate.longitude)
        }
        if let live = LiveShare.shared.link { text += " Suivi en direct : \(live.absoluteString)" }
        let topic = Prefs.ntfyTopic.trimmingCharacters(in: .whitespaces)
        if !topic.isEmpty, let url = URL(string: "https://ntfy.sh/\(topic)") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Alerte panique", forHTTPHeaderField: "Title")
            req.setValue("urgent", forHTTPHeaderField: "Priority")
            req.setValue("rotating_light", forHTTPHeaderField: "Tags")
            req.httpBody = text.data(using: .utf8)
            URLSession.shared.dataTask(with: req).resume()
        }
        SafetyMonitor.shared.notify(title: "🚨 Alerte panique", body: topic.isEmpty ? "Touche pour envoyer le SMS d'alerte." : "Tes proches ont été prévenus avec ta position.")
        SafetyMonitor.shared.openSMS(text)
    }
}

extension LightSOS {
    /// Phare stroboscopique (4 éclairs / s).
    func strobe(seconds: Double) {
        let ble = BLEManager.shared
        guard ble.state == .connected, ble.supportsLight else { return }
        let end = Date().addingTimeInterval(seconds)
        var on = false
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { t in
            guard Date() < end, Panic.shared.active, BLEManager.shared.state == .connected else {
                t.invalidate()
                BLEManager.shared.setLight(.on)
                return
            }
            on.toggle()
            BLEManager.shared.setLight(on ? .on : .off)
        }
    }
}

struct PanicButton: View {
    @ObservedObject private var panic = Panic.shared
    @State private var holding = false

    var body: some View {
        if panic.active {
            Button(role: .destructive) { panic.stop() } label: {
                Label("Arrêter l'alerte", systemImage: "xmark.octagon.fill").frame(maxWidth: .infinity).bold()
            }
        } else {
            Text(holding ? "Maintiens…" : "Maintiens 2 s pour l'alerte panique")
                .bold().frame(maxWidth: .infinity, minHeight: 60)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.red.opacity(holding ? 0.8 : 0.35)))
                .foregroundStyle(.white)
                .onLongPressGesture(minimumDuration: 2, pressing: { holding = $0 }) {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    panic.trigger()
                }
        }
    }
}

// MARK: - Mode pluie automatique

final class RainMode: ObservableObject {
    static let shared = RainMode()
    @AppStorage("rainMode") var enabled = true
    @AppStorage("rainModePedals") var softPedals = true
    @Published private(set) var active = false
    private var lastRain = Date.distantPast
    private var pedalsPending = false

    var extraMargin: Double { active ? 8 : 0 }

    func update(raining: Bool) {
        guard enabled else { active = false; return }
        if raining {
            lastRain = Date()
            if !active {
                active = true
                pedalsPending = softPedals
                VoiceAnnouncer.shared.speak("Il pleut : sol mouillé, freine plus tôt et évite les marquages et plaques d'égout.", urgent: true)
                SafetyMonitor.shared.notify(title: "🌧️ Mode pluie", body: "Alarmes avancées de 8 points\(softPedals ? ", pédales souples au prochain arrêt" : ""). Freine plus tôt.")
            }
        } else if active, Date().timeIntervalSince(lastRain) > 1800 {
            active = false
            VoiceAnnouncer.shared.speak("Fin du mode pluie")
        }
    }

    /// Changement de pédales uniquement à l'arrêt (jamais en roulant).
    func ingest(_ d: WheelData, manager: BLEManager) {
        guard pedalsPending, abs(d.speed) < 1, manager.supportsPedals else { return }
        pedalsPending = false
        manager.setPedals(.soft)
    }
}

// MARK: - Pression des pneus selon la température

final class TirePressure: ObservableObject {
    static let shared = TirePressure()
    @AppStorage("tireBar") var bar = 2.5
    @AppStorage("tireRefTemp") var refTemp = -100.0
    @AppStorage("tireRefDate") var refDate = 0.0
    @AppStorage("tireAlerts") var alerts = true

    /// ≈ −0,1 bar par 10 °C de baisse (loi des gaz, pneu de gyroroue).
    func expected(at temp: Double) -> Double { bar + (temp - refTemp) * 0.01 }

    func inflatedNow() {
        refTemp = RideWeather.shared.forecast?.temperature ?? refTemp
        refDate = Date().timeIntervalSince1970
    }

    func check() {
        guard alerts, refTemp > -50, let t = RideWeather.shared.forecast?.temperature, abs(t - refTemp) >= 10 else { return }
        let key = "tireNotified"
        guard Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: key) > 5 * 86400 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        let now = expected(at: t)
        let body = t < refTemp
            ? String(format: "Il fait %.0f °C de moins que quand tu as gonflé : ton pneu est vers %.1f bar au lieu de %.1f. Regonfle à %.1f bar (pneu sous-gonflé = plus de consommation et moins de stabilité).", refTemp - t, now, bar, bar)
            : String(format: "Il fait %.0f °C de plus que quand tu as gonflé : ton pneu est vers %.1f bar. Vérifie qu'il ne dépasse pas la pression max indiquée sur le flanc.", t - refTemp, now)
        SafetyMonitor.shared.notify(title: "🛞 Pression du pneu", body: body)
    }
}

// MARK: - Rodage d'une roue neuve

enum BreakIn {
    static let steps: [(km: Double, title: String, body: String)] = [
        (0, "Rodage : roue neuve 🎉", "Pendant les 100 premiers km : accélère et freine en douceur, pas de vitesse max ni de grosses montées. Le moteur, les roulements et la batterie se rodent."),
        (20, "Rodage : 20 km", "Contrôle la pression du pneu : un pneu neuf se détend et perd souvent un peu de pression au début."),
        (50, "Rodage : 50 km", "Vérifie le serrage des vis (axe, pédales, coque) et la pression du pneu. Les vis peuvent se desserrer au début."),
        (100, "Rodage terminé ✓", "Tu peux exploiter ta roue normalement. Pense à une première charge complète à 100 % pour équilibrer les cellules."),
    ]

    static func ingest(_ d: WheelData, manager: BLEManager) {
        guard let id = manager.currentWheelID, d.totalDistance > 0 else { return }
        let startKey = "breakIn.start.\(id)"
        if UserDefaults.standard.object(forKey: startKey) == nil {
            // Suivi seulement pour les roues découvertes avec moins de 100 km
            UserDefaults.standard.set(d.totalDistance < 100 ? d.totalDistance : -1, forKey: startKey)
        }
        guard UserDefaults.standard.double(forKey: startKey) >= 0 else { return }
        let doneKey = "breakIn.done.\(id)"
        var done = UserDefaults.standard.integer(forKey: doneKey)
        while done < steps.count, d.totalDistance >= steps[done].km {
            let s = steps[done]
            if !(done == 0 && d.totalDistance > 20) {
                SafetyMonitor.shared.notify(title: s.title, body: s.body)
                if done > 0 { VoiceAnnouncer.shared.speak(s.title) }
            }
            done += 1
            UserDefaults.standard.set(done, forKey: doneKey)
        }
    }
}

// MARK: - Charge en heures creuses

enum OffPeak {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "offPeakReminder") as? Bool ?? true }
    static var startHour: Int { UserDefaults.standard.object(forKey: "offPeakStart") as? Int ?? 22 }

    /// Roue garée à la maison le soir, batterie sous 70 % → rappel à l'heure des heures creuses.
    static func wheelParked(battery: Double, name: String?) {
        guard enabled, battery < 70, let home = ReturnHome.shared.home,
              let here = TripRecorder.shared.lastLocation, here.distance(from: home) < 300 else { return }
        let cal = Calendar.current
        let now = Date()
        let weekend = cal.isDateInWeekend(now)
        let c = UNMutableNotificationContent()
        c.sound = .default
        c.title = "🔌 Heures creuses"
        if weekend {
            c.body = "C'est le week-end : électricité au tarif heures creuses toute la journée (bi-horaire). Tu peux brancher \(name ?? "ta roue") maintenant."
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "offpeak", content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)))
            return
        }
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = startHour; comps.minute = 0
        guard let when = cal.date(from: comps), when > now else { return }
        c.body = String(format: "Il est %d h : branche %@ maintenant (batterie %.0f %%), l'électricité est moins chère jusqu'à 7 h.", startHour, name ?? "ta roue", battery)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "offpeak", content: c,
            trigger: UNCalendarNotificationTrigger(dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: when), repeats: false)))
    }
}

// MARK: - « Et si j'avais roulé à 22 km/h ? »

enum WhatIf {
    struct Result { var cap: Double; var extraMinutes: Double; var savedWh: Double; var extraKm: Double }

    static func compute(_ trip: Trip, cap: Double = 22) -> Result? {
        let bins = EcoSpeed.bins(wheelName: trip.wheelName)
        guard bins.count >= 3 else { return nil }
        func wh(_ v: Double) -> Double? {
            let b = Int(v / 2) * 2
            return bins.first { $0.speed == b }?.whPerKm ?? bins.min { abs($0.speed - b) < abs($1.speed - b) }?.whPerKm
        }
        guard let capWh = wh(cap) else { return nil }
        var extraS = 0.0, saved = 0.0
        let s = trip.samples
        guard s.count > 10 else { return nil }
        for i in 1..<s.count {
            let dt = s[i].t - s[i - 1].t
            guard dt > 0, dt < 5, s[i].speed > cap else { continue }
            let km = s[i].speed * dt / 3600
            extraS += km / cap * 3600 - dt
            if let w = wh(s[i].speed) { saved += km * max(0, w - capWh) }
        }
        guard extraS > 5 else { return nil }
        let avg = (trip.energyWh ?? 0) / max(0.1, trip.distance)
        return Result(cap: cap, extraMinutes: extraS / 60, savedWh: saved, extraKm: avg > 0 ? saved / avg : 0)
    }
}

struct WhatIfSection: View {
    let trip: Trip
    var body: some View {
        if let r = WhatIf.compute(trip) {
            Section("Et si j'avais roulé à 22 km/h ?") {
                Label(String(format: "%.0f Wh économisés ≈ +%.1f km d'autonomie", r.savedWh, r.extraKm), systemImage: "leaf.fill").foregroundStyle(.green)
                Label(String(format: "seulement %@ de plus", r.extraMinutes < 1 ? String(format: "%.0f s", r.extraMinutes * 60) : String(format: "%.1f min", r.extraMinutes)), systemImage: "clock")
            }
        }
    }
}

// MARK: - Résumé vidéo automatique (meilleurs moments + télémétrie)

enum HighlightReel {
    struct Moment { var tripT: Double; var score: Double }

    /// Meilleurs moments du trajet : pointes de vitesse, fortes accélérations, PWM élevé.
    static func moments(_ trip: Trip, count: Int) -> [Double] {
        let s = trip.samples
        guard s.count > 20 else { return [] }
        var m: [Moment] = []
        for i in 1..<s.count {
            let acc = max(0, s[i].speed - s[i - 1].speed)
            let score = s[i].speed / 25 + acc / 4 + (s[i].pwm ?? 0) / 100
            m.append(Moment(tripT: s[i].t, score: score))
        }
        var picked: [Double] = []
        for x in m.sorted(by: { $0.score > $1.score }) where !picked.contains(where: { abs($0 - x.tripT) < 12 }) {
            picked.append(x.tripT)
            if picked.count == count { break }
        }
        return picked.sorted()
    }

    static func make(video: URL, trip: Trip, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration).seconds
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw NSError(domain: "video", code: 1) }
        let created = try? await asset.load(.creationDate)?.load(.dateValue)
        let videoStart = created ?? trip.start                       // date de début du film
        let offset = videoStart.timeIntervalSince(trip.start)        // t du trajet au début du film
        // Moments qui tombent pendant le film
        let candidates = moments(trip, count: 30).filter { $0 - offset > 2 && $0 - offset < duration - 3 }
        let chosen = Array(candidates.prefix(10))
        guard !chosen.isEmpty else { throw NSError(domain: "video", code: 2, userInfo: [NSLocalizedDescriptionKey: "La vidéo ne correspond pas à l'heure du trajet"]) }

        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw NSError(domain: "video", code: 3) }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let ca = aTrack != nil ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        var map: [(compStart: Double, srcStart: Double, len: Double)] = []
        var cursor = CMTime.zero
        for c in chosen {
            let src = max(0, c - offset - 3), len = min(6.0, duration - src)
            let range = CMTimeRange(start: CMTime(seconds: src, preferredTimescale: 600), duration: CMTime(seconds: len, preferredTimescale: 600))
            try cv.insertTimeRange(range, of: vTrack, at: cursor)
            if let aTrack, let ca { try? ca.insertTimeRange(range, of: aTrack, at: cursor) }
            map.append((cursor.seconds, src, len))
            cursor = cursor + range.duration
        }
        cv.preferredTransform = try await vTrack.load(.preferredTransform)

        let samples = trip.samples
        func telemetry(at compT: Double) -> TripSample? {
            guard let seg = map.last(where: { compT >= $0.compStart }) else { return nil }
            let tripT = seg.srcStart + (compT - seg.compStart) + offset
            return samples.min { abs($0.t - tripT) < abs($1.t - tripT) }
        }
        let videoComp = try await AVVideoComposition.videoComposition(with: comp) { req in
            let t = req.compositionTime.seconds
            var img = req.sourceImage
            if let s = telemetry(at: t), let hud = HighlightReel.hud(s, size: req.renderSize) {
                img = CIImage(image: hud)!.composited(over: img)
            }
            req.finish(with: img, context: nil)
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("lynxdash-resume-\(Int(Date().timeIntervalSince1970)).mp4")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPreset1920x1080) else { throw NSError(domain: "video", code: 4) }
        export.outputURL = out
        export.outputFileType = .mp4
        export.videoComposition = videoComp
        let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in progress(Double(export.progress)) }
        await export.export()
        timer.invalidate()
        if let e = export.error { throw e }
        return out
    }

    /// Bandeau de télémétrie dessiné en bas de l'image.
    static func hud(_ s: TripSample, size: CGSize) -> UIImage? {
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { _ in
            let h = size.height * 0.16
            UIColor.black.withAlphaComponent(0.45).setFill()
            UIBezierPath(rect: CGRect(x: 0, y: size.height - h, width: size.width, height: h)).fill()
            let big: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: h * 0.55, weight: .black), .foregroundColor: UIColor.white]
            let small: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: h * 0.22, weight: .bold), .foregroundColor: UIColor.white]
            let y = size.height - h * 0.85
            (String(format: "%.0f", s.speed) as NSString).draw(at: CGPoint(x: h * 0.4, y: y), withAttributes: big)
            ("km/h" as NSString).draw(at: CGPoint(x: h * 0.4, y: y + h * 0.58), withAttributes: small)
            var line = String(format: "🔋 %.0f %%   🌡 %.0f °C", s.battery, s.temp)
            if let p = s.pwm { line = String(format: "PWM %.0f %%   ", p) + line }
            (line as NSString).draw(at: CGPoint(x: size.width * 0.32, y: size.height - h * 0.62), withAttributes: small)
            ("LynxDash · Gyrocare" as NSString).draw(at: CGPoint(x: size.width - h * 3.2, y: size.height - h * 0.62), withAttributes: small)
        }
    }
}

struct HighlightReelView: View {
    let trip: Trip
    @State private var item: PhotosPickerItem?
    @State private var progress: Double?
    @State private var result: URL?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                PhotosPicker(selection: $item, matching: .videos) {
                    Label("Choisir la vidéo filmée pendant ce trajet", systemImage: "video.badge.plus")
                }
                if let p = progress { ProgressView(value: p) { Text("Montage… \(Int(p * 100)) %") } }
                if let e = error { Text(e).foregroundStyle(Theme.ember) }
                if let r = result {
                    ShareLink(item: r) { Label("Partager le résumé", systemImage: "square.and.arrow.up").bold() }
                    Button("Enregistrer dans Photos", systemImage: "square.and.arrow.down") {
                        PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: r) })
                    }
                }
            } footer: {
                Text("Filme ta sortie avec l'appareil photo de l'iPhone (sur le torse ou le guidon). L'appli retrouve les meilleurs moments (pointes de vitesse, accélérations, effort) grâce à l'heure de la vidéo, garde jusqu'à 10 passages de 6 s et incruste la vitesse, le PWM et la batterie.")
            }
        }
        .themedList()
        .navigationTitle("Résumé vidéo")
        .onChange(of: item) { _, it in
            guard let it else { return }
            error = nil; result = nil; progress = 0
            Task {
                do {
                    guard let movie = try await it.loadTransferable(type: VideoFile.self) else { throw NSError(domain: "video", code: 5) }
                    let url = try await HighlightReel.make(video: movie.url, trip: trip) { p in DispatchQueue.main.async { progress = p } }
                    result = url
                } catch {
                    self.error = error.localizedDescription
                }
                progress = nil
            }
        }
    }
}

struct VideoFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("source-\(UUID().uuidString).\(received.file.pathExtension)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return VideoFile(url: dest)
        }
    }
}

// MARK: - Carte de l'effort (PWM)

struct EffortSegment: Identifiable {
    let id = UUID()
    var coords: [CLLocationCoordinate2D]
    var level: Int        // 0 vert, 1 jaune, 2 orange, 3 rouge
    var color: Color { [Color.green, Color.yellow, Color.orange, Color.red][level] }
}

enum EffortMap {
    static func segments(_ trips: [Trip]) -> [EffortSegment] {
        var out: [EffortSegment] = []
        for t in trips.prefix(60) {
            var cur: EffortSegment?
            for s in t.samples {
                guard let la = s.lat, let lo = s.lon, let p = s.pwm else { continue }
                let lvl = p >= 85 ? 3 : (p >= 70 ? 2 : (p >= 50 ? 1 : 0))
                let c = CLLocationCoordinate2D(latitude: la, longitude: lo)
                if var x = cur, x.level == lvl {
                    x.coords.append(c); cur = x
                } else {
                    if let x = cur { out.append(x) }
                    cur = EffortSegment(coords: (cur?.coords.last.map { [$0] } ?? []) + [c], level: lvl)
                }
            }
            if let x = cur { out.append(x) }
        }
        return out.filter { $0.coords.count > 1 }
    }
}

struct EffortMapView: View {
    @State private var segs: [EffortSegment] = []

    var body: some View {
        VStack(spacing: 0) {
            Map {
                ForEach(segs) { s in MapPolyline(coordinates: s.coords).stroke(s.color, lineWidth: s.level >= 2 ? 5 : 3) }
                UserAnnotation()
            }
            HStack(spacing: 14) {
                ForEach(Array(zip(["< 50 %", "50–70", "70–85", "> 85 %"], [Color.green, .yellow, .orange, .red])), id: \.0) { l, c in
                    Label(l, systemImage: "circle.fill").foregroundStyle(c)
                }
            }
            .font(.caption)
            .padding()
            .background(.ultraThinMaterial)
        }
        .navigationTitle("Carte de l'effort (PWM)")
        .navigationBarTitleDisplayMode(.inline)
        .task { segs = EffortMap.segments(TripStore.shared.trips) }
    }
}

// MARK: - Réglages de ces fonctions

struct RiderExtrasView: View {
    @ObservedObject private var rain = RainMode.shared
    @ObservedObject private var tire = TirePressure.shared
    @AppStorage("offPeakReminder") private var offPeak = true
    @AppStorage("offPeakStart") private var offPeakStart = 22
    @AppStorage("tunnelLight") private var tunnel = true
    @AppStorage("groupGap") private var groupGap = 400.0
    @State private var inflated = false

    var body: some View {
        List {
            Section {
                PanicButton()
            } header: {
                Text("Alerte panique")
            } footer: {
                Text("Sirène forte 1 min, phare stroboscopique, position en direct et alerte à ton contact d'urgence (ntfy + SMS). Aussi : « Dis Siri, alerte panique avec LynxDash », ou 4 appuis sur le bouton guidon.")
            }
            Section {
                Toggle("Mode pluie automatique", isOn: $rain.enabled)
                if rain.enabled { Toggle("Pédales souples sous la pluie (à l'arrêt)", isOn: $rain.softPedals) }
                if rain.active { Label("Mode pluie actif", systemImage: "cloud.rain.fill").foregroundStyle(.blue) }
            } footer: {
                Text("Quand le radar détecte de la pluie à ta position : annonce, alarmes avancées de 8 points, et pédales souples au prochain arrêt (jamais en roulant). Fin après 30 min sans pluie.")
            }
            Section {
                Stepper(String(format: "Pression conseillée : %.1f bar", tire.bar), value: $tire.bar, in: 1.5...4, step: 0.1)
                Button(inflated ? "Noté ✓" : "Je viens de gonfler mon pneu", systemImage: "gauge.with.needle") {
                    tire.inflatedNow(); inflated = true
                }
                if tire.refDate > 0, tire.refTemp > -50 {
                    LabeledContent("Gonflé le", value: Date(timeIntervalSince1970: tire.refDate).formatted(date: .abbreviated, time: .omitted) + String(format: " à %.0f °C", tire.refTemp))
                    if let t = RideWeather.shared.forecast?.temperature {
                        LabeledContent("Pression estimée aujourd'hui", value: String(format: "%.2f bar (%.0f °C)", tire.expected(at: t), t))
                    }
                }
                Toggle("Rappel quand la température change", isOn: $tire.alerts)
            } header: {
                Text("Pression des pneus")
            } footer: {
                Text("Un pneu perd environ 0,1 bar quand la température baisse de 10 °C. L'appli te prévient quand l'écart devient important.")
            }
            Section {
                Toggle("Phare automatique en tunnel", isOn: $tunnel)
                VStack(alignment: .leading) {
                    Text("Sortie de groupe : prévenir au-delà de \(Int(groupGap)) m d'écart")
                    Slider(value: $groupGap, in: 200...1000, step: 50)
                }
            } footer: {
                Text("Tunnel : en journée, si le GPS décroche d'un coup en roulant, le phare s'allume, puis s'éteint 5 s après la sortie. Groupe : pendant une sortie de groupe en direct, celui de devant entend « Karim est à 400 m derrière, ralentis » et celui qui décroche entend la direction prise par le groupe.")
            }
            Section {
                Toggle("Rappel de charge en heures creuses", isOn: $offPeak)
                if offPeak { Stepper("Début des heures creuses : \(offPeakStart) h", value: $offPeakStart, in: 18...24) }
            } footer: {
                Text("Quand tu gares la roue à la maison le soir avec moins de 70 %, rappel à l'heure des heures creuses (tarif bi-horaire). Le week-end, c'est heures creuses toute la journée. Définis ta maison dans « Retour à la maison ».")
            }
        }
        .themedList()
        .navigationTitle("Sécurité et confort")
    }
}
