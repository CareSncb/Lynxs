import SwiftUI

// MARK: - Trophées

struct Trophy: Identifiable {
    enum Tier { case bronze, silver, gold, legend
        var color: Color {
            switch self {
            case .bronze: return Color(red: 0.80, green: 0.50, blue: 0.25)
            case .silver: return Color(red: 0.78, green: 0.80, blue: 0.84)
            case .gold: return Theme.gold
            case .legend: return Theme.ember
            }
        }
    }
    var id: String
    var title: String
    var detail: String
    var icon: String
    var tier: Tier
    /// Progression de 0 à 1.
    var progress: Double
    var progressText: String
    var unlocked: Bool { progress >= 1 }
}

enum Trophies {
    static func all() -> [Trophy] {
        let trips = TripStore.shared.trips
        let cal = Calendar.current
        let total = trips.reduce(0) { $0 + $1.distance }
        let longest = trips.map(\.distance).max() ?? 0
        let days = Set(trips.map { cal.startOfDay(for: $0.start) })
        let best = Streak.best(in: days)
        let hours = trips.reduce(0) { $0 + ($1.rideSeconds ?? $1.duration) } / 3600
        let wh = trips.reduce(0) { $0 + ($1.energyWh ?? 0) }

        func isNight(_ t: Trip) -> Bool {
            guard let s = t.samples.first(where: { $0.lat != nil }), let la = s.lat, let lo = s.lon else {
                let h = cal.component(.hour, from: t.start); return h >= 21 || h < 6
            }
            return SolarTimes.isDark(at: t.start, location: CLLocationLike(lat: la, lon: lo))
        }
        let night = trips.filter { isNight($0) && $0.distance >= 2 }.count
        let early = trips.filter { cal.component(.hour, from: $0.start) < 7 && $0.distance >= 2 }.count
        let cold = trips.filter { ($0.ambientTemp ?? 99) <= 3 && $0.distance >= 2 }.count
        let hot = trips.filter { ($0.ambientTemp ?? -99) >= 28 && $0.distance >= 2 }.count
        let perfect = trips.prefix(200).filter { DrivingScore.compute($0)?.score == 100 && $0.distance >= 3 }.count
        let thisYear = cal.component(.year, from: Date())
        let months = Set(trips.filter { cal.component(.year, from: $0.start) == thisYear }.map { cal.component(.month, from: $0.start) }).count
        let wheels = Set(trips.map(\.wheelName)).count
        let hazards = HazardReporter.shared.hazards.filter { $0.by == Leaderboard.shared.memberID && $0.kind == .manual }.count
        let calm = trips.filter { $0.distance >= 10 && ($0.maxPWM ?? 100) < 60 }.count

        func t(_ id: String, _ title: String, _ detail: String, _ icon: String, _ tier: Trophy.Tier,
               _ value: Double, _ goal: Double, unit: String = "") -> Trophy {
            let v = min(value, goal)
            let txt = unit.isEmpty ? "\(Int(v)) / \(Int(goal))" : "\(Int(v)) / \(Int(goal)) \(unit)"
            return Trophy(id: id, title: title, detail: detail, icon: icon, tier: tier,
                          progress: goal > 0 ? min(1, value / goal) : 0, progressText: txt)
        }

        return [
            t("km100", "Premiers tours de roue", "100 km au total", "road.lanes", .bronze, total, 100, unit: "km"),
            t("km500", "Habitué", "500 km au total", "road.lanes", .silver, total, 500, unit: "km"),
            t("km1000", "Millénaire", "1 000 km au total", "road.lanes", .gold, total, 1000, unit: "km"),
            t("km5000", "Grand voyageur", "5 000 km au total", "globe.europe.africa.fill", .gold, total, 5000, unit: "km"),
            t("km10000", "Légende du bitume", "10 000 km au total", "crown.fill", .legend, total, 10000, unit: "km"),
            t("ride20", "Belle balade", "Une sortie de 20 km", "point.topleft.down.to.point.bottomright.curvepath.fill", .bronze, longest, 20, unit: "km"),
            t("ride50", "Aventurier", "Une sortie de 50 km", "point.topleft.down.to.point.bottomright.curvepath.fill", .silver, longest, 50, unit: "km"),
            t("ride100", "Centurion", "Une sortie de 100 km", "flag.checkered", .legend, longest, 100, unit: "km"),
            t("streak7", "Une semaine pile", "7 jours d'affilée", "flame.fill", .silver, Double(best), 7, unit: "j"),
            t("streak30", "Inarrêtable", "30 jours d'affilée", "flame.fill", .legend, Double(best), 30, unit: "j"),
            t("rides10", "Ça devient une habitude", "10 trajets", "repeat", .bronze, Double(trips.count), 10),
            t("rides100", "Accro", "100 trajets", "repeat.circle.fill", .gold, Double(trips.count), 100),
            t("hours50", "Toujours en selle", "50 heures de roulage", "clock.fill", .gold, hours, 50, unit: "h"),
            t("night", "Oiseau de nuit", "5 trajets de nuit", "moon.stars.fill", .silver, Double(night), 5),
            t("early", "Lève-tôt", "5 trajets avant 7 h", "sunrise.fill", .silver, Double(early), 5),
            t("cold", "Ours polaire", "Rouler par 3 °C ou moins", "snowflake", .silver, Double(cold), 1),
            t("hot", "Canicule", "Rouler par 28 °C ou plus", "sun.max.fill", .bronze, Double(hot), 1),
            t("perfect", "Conduite parfaite", "Un trajet de 3 km noté 100/100", "star.circle.fill", .gold, Double(perfect), 1),
            t("calm", "Zen", "3 sorties de 10 km sans dépasser 60 % de PWM", "leaf.fill", .silver, Double(calm), 3),
            t("months", "Toutes saisons", "Rouler chaque mois de l'année", "calendar", .legend, Double(months), 12, unit: "mois"),
            t("kwh", "Électrique", "10 kWh consommés", "bolt.fill", .silver, wh / 1000, 10, unit: "kWh"),
            t("wheels", "Collectionneur", "Rouler avec 3 roues différentes", "square.stack.3d.up.fill", .gold, Double(wheels), 3),
            t("hazard", "Vigilant", "Signaler 3 dangers", "exclamationmark.triangle.fill", .bronze, Double(hazards), 3),
        ]
    }

    /// À appeler après un trajet : notifie les trophées nouvellement débloqués.
    static func unlockDates() -> [String: Date] {
        (UserDefaults.standard.dictionary(forKey: "trophiesDates") as? [String: Double] ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }
    }

    static func checkNew() {
        let key = "trophiesUnlocked"
        var known = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let first = UserDefaults.standard.object(forKey: key) == nil
        let unlocked = all().filter(\.unlocked)
        let fresh = unlocked.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return }
        fresh.forEach { known.insert($0.id) }
        UserDefaults.standard.set(Array(known), forKey: key)
        var dates = UserDefaults.standard.dictionary(forKey: "trophiesDates") as? [String: Double] ?? [:]
        for tr in fresh where dates[tr.id] == nil { dates[tr.id] = Date().timeIntervalSince1970 }
        UserDefaults.standard.set(dates, forKey: "trophiesDates")
        // Première ouverture : on enregistre sans inonder de notifications
        guard !first else { return }
        for tr in fresh.prefix(3) {
            SafetyMonitor.shared.notify(title: "🏆 Trophée débloqué : \(tr.title)", body: tr.detail)
        }
        if let tr = fresh.first { VoiceAnnouncer.shared.speak("Trophée débloqué : \(tr.title)") }
    }
}

struct TrophiesView: View {
    @State private var list: [Trophy] = []
    @State private var selected: Trophy?

    var body: some View {
        let done = list.filter(\.unlocked).count
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 4) {
                    Text("\(done) / \(list.count)").font(.system(size: 44, weight: .heavy, design: .rounded))
                        .foregroundStyle(Theme.brandGradient)
                    Text("trophées débloqués").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 14)], spacing: 18) {
                    ForEach(list.sorted { ($0.unlocked ? 1 : 0, $0.progress) > ($1.unlocked ? 1 : 0, $1.progress) }) { tr in
                        Button { selected = tr } label: { TrophyBadge(trophy: tr) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
            .padding(.bottom, 24)
        }
        .background(AppBackground())
        .navigationTitle("Trophées")
        .onAppear {
            list = Trophies.all()
            Trophies.checkNew()
        }
        .sheet(item: $selected) { tr in
            VStack(spacing: 18) {
                TrophyBadge(trophy: tr, size: 120)
                Text(tr.detail).font(.title3)
                ProgressView(value: tr.progress).tint(tr.tier.color).padding(.horizontal, 40)
                Text(tr.unlocked ? "Débloqué ✓" : tr.progressText).font(.headline.monospacedDigit())
                    .foregroundStyle(tr.unlocked ? tr.tier.color : .secondary)
            }
            .padding()
            .presentationDetents([.medium])
        }
    }
}

struct TrophyBadge: View {
    var trophy: Trophy
    var size: CGFloat = 72

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().fill(trophy.unlocked ? trophy.tier.color.opacity(0.22) : Color.white.opacity(0.05))
                Circle().trim(from: 0, to: trophy.progress)
                    .stroke(trophy.tier.color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: trophy.unlocked ? trophy.icon : "lock.fill")
                    .font(.system(size: size * 0.38, weight: .bold))
                    .foregroundStyle(trophy.unlocked ? trophy.tier.color : .secondary)
            }
            .frame(width: size, height: size)
            Text(trophy.title).font(.caption.bold()).multilineTextAlignment(.center).lineLimit(2)
                .foregroundStyle(trophy.unlocked ? .primary : .secondary)
        }
    }
}
