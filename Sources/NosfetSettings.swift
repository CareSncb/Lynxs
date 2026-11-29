import SwiftUI

/// Réglages des roues Nosfet, d'après le protocole de l'appli officielle Nosfet 2.0
/// (trames « LdAp », catégorie 2 : lecture = commande 0, écriture = commande 16).
enum NosfetField: Int, CaseIterable {
    case headLight = 0, clearTrip = 1, pedalMode = 2, pedalRange = 3, pedalAngle = 4,
         tiltBack = 5, highPWM = 6, alertSpeed = 7, backlight = 8, levelCalib = 9,
         transport = 10, imperial = 11, voltCorrection = 12, lowSpeed = 13, highSpeed = 14,
         sideTilt = 15, volume = 16, chargeOffset = 17, chargeBase = 18, accelAssist = 19, sprint = 21, overVolt = 22

    var signed: Bool { self == .pedalAngle || self == .voltCorrection }

    func value(_ cfg: [Int]?) -> Int? {
        guard let cfg, rawValue < cfg.count else { return nil }
        let v = cfg[rawValue]
        return signed && v > 127 ? v - 256 : v
    }
}

/// Réglage numérique : lu dans la roue, modifié localement, envoyé sur « Appliquer ».
private struct NosfetStepper: View {
    @EnvironmentObject var ble: BLEManager
    let title: LocalizedStringKey
    let field: NosfetField
    let range: ClosedRange<Int>
    var step = 1
    var unit = ""
    var scale: Double = 1
    @Binding var pending: [Int: Int]

    var body: some View {
        let current = pending[field.rawValue] ?? field.value(ble.nosfetConfig) ?? range.lowerBound
        Stepper(value: Binding(get: { min(max(current, range.lowerBound), range.upperBound) },
                               set: { pending[field.rawValue] = $0 }),
                in: range, step: step) {
            HStack {
                Text(title)
                Spacer()
                Text(scale == 1 ? "\(current)\(unit)" : String(format: "%.1f%@", Double(current) * scale, unit))
                    .foregroundStyle(pending[field.rawValue] != nil ? Color.orange : Color.secondary)
                    .monospacedDigit()
            }
        }
    }
}

private struct NosfetApplyRow: View {
    @EnvironmentObject var ble: BLEManager
    @Binding var pending: [Int: Int]
    var body: some View {
        if !pending.isEmpty {
            Button {
                ble.nosfetWrite(pending)
                pending.removeAll()
            } label: {
                Label("Appliquer \(pending.count) modification(s)", systemImage: "checkmark.circle.fill")
            }
            Button("Annuler", role: .cancel) { pending.removeAll() }
        }
    }
}

/// Réglages de confort, accessibles à tous.
struct NosfetSettingsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var pending: [Int: Int] = [:]
    @State private var confirmClear = false

    private var cfg: [Int]? { ble.nosfetConfig }

    var body: some View {
        List {
            if !ble.isLdAp {
                Section { Text("Connecte une roue Leaperkim ou Nosfet récente pour accéder à ses réglages.").foregroundStyle(.secondary) }
            } else if cfg == nil {
                Section {
                    HStack { ProgressView(); Text("Lecture des réglages de la roue…") }
                    Button("Relire") { ble.nosfetRequestConfig() }
                }
            } else {
                Section {
                    Picker("Mode des pédales", selection: Binding(
                        get: { pending[NosfetField.pedalMode.rawValue] ?? max(1, NosfetField.pedalMode.value(cfg) ?? 1) },
                        set: { pending[NosfetField.pedalMode.rawValue] = $0 })) {
                        Text("Souple").tag(1); Text("Moyen").tag(2); Text("Ferme").tag(3)
                    }
                    NosfetStepper(title: "Fermeté fine", field: .pedalRange, range: 0...100, step: 5, unit: " %", pending: $pending)
                    NosfetStepper(title: "Inclinaison des pédales", field: .pedalAngle, range: -8...8, pending: $pending)
                } header: { Text("Conduite") } footer: {
                    Text("L'inclinaison règle l'angle de repos des pédales (négatif = nez vers le bas).")
                }

                Section {
                    NosfetStepper(title: "Luminosité de l'écran", field: .backlight, range: 0...100, step: 10, unit: " %", pending: $pending)
                    NosfetStepper(title: "Volume de la roue", field: .volume, range: 0...100, step: 10, unit: " %", pending: $pending)
                    NosfetStepper(title: "Protection chute latérale", field: .sideTilt, range: 35...75, step: 5, unit: "°", pending: $pending)
                    Toggle("Mode transport (coupe le moteur à l'arrêt)", isOn: Binding(
                        get: { (pending[NosfetField.transport.rawValue] ?? NosfetField.transport.value(cfg) ?? 0) == 1 },
                        set: { pending[NosfetField.transport.rawValue] = $0 ? 1 : 0 }))
                    Toggle("Mode basse vitesse", isOn: Binding(
                        get: { (pending[NosfetField.lowSpeed.rawValue] ?? NosfetField.lowSpeed.value(cfg) ?? 0) == 1 },
                        set: { pending[NosfetField.lowSpeed.rawValue] = $0 ? 1 : 0 }))
                } header: { Text("Roue") } footer: {
                    Text("Protection chute latérale : angle au-delà duquel le moteur se coupe quand la roue tombe sur le côté.")
                }

                Section { NosfetApplyRow(pending: $pending) }

                Section {
                    NavigationLink { NosfetLevelView() } label: { Label("Calibrer le niveau (gyroscope)", systemImage: "level") }
                    Button { ble.nosfetSetTime() } label: { Label("Mettre la roue à l'heure", systemImage: "clock.arrow.circlepath") }
                    Button(role: .destructive) { confirmClear = true } label: { Label("Remettre le trajet à zéro", systemImage: "arrow.counterclockwise") }
                } header: { Text("Outils") }

                NosfetLiveSection()
            }
        }
        .themedList()
        .navigationTitle("Réglages Nosfet")
        .onAppear { ble.nosfetRequestConfig() }
        .confirmationDialog("Remettre le compteur de trajet de la roue à zéro ?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Remettre à zéro", role: .destructive) { ble.nosfetWrite([NosfetField.clearTrip.rawValue: 0]) }
        }
    }
}

/// Mesures supplémentaires envoyées par les Nosfet (courant batterie réel, % du BMS).
struct NosfetLiveSection: View {
    @EnvironmentObject var ble: BLEManager
    var body: some View {
        Section("Mesures de la roue") {
            if let b = ble.data.batteryCurrent {
                LabeledContent("Courant batterie", value: String(format: "%.1f A", b))
                LabeledContent("Puissance réelle", value: String(format: "%.0f W", b * ble.data.voltage))
            }
            if let s = ble.data.bmsSOC { LabeledContent("Charge (BMS de la roue)", value: String(format: "%.0f %%", s)) }
            LabeledContent("Courant moteur", value: String(format: "%.1f A", ble.data.phaseCurrent))
            if let p = ble.data.phasePeak { LabeledContent("Pic de courant moteur", value: String(format: "%.1f A", p)) }
            if let c = ble.data.chargeCurrent, ble.data.isCharging { LabeledContent("Courant de charge", value: String(format: "%.1f A", c)) }
            if let m = ble.data.mosTemp { LabeledContent("Température MOSFET", value: String(format: "%.1f °C", m)) }
            if let c = ble.data.chipTemp { LabeledContent("Température de la puce", value: String(format: "%.1f °C", c)) }
            if let r = ble.data.rollAngle { LabeledContent("Inclinaison latérale", value: String(format: "%.1f°", r)) }
            if let c = ble.data.bmsCurrents, c.count == 2 {
                LabeledContent("Courant BMS gauche / droit", value: String(format: "%.1f A / %.1f A", c[0], c[1]))
            }
            if let v = ble.data.usbVoltage, v > 0.5 {
                LabeledContent("Prise USB", value: String(format: "%.1f V · %.2f A", v, ble.data.usbCurrent ?? 0))
            }
        }
    }
}

/// Calibrage du niveau : roue posée bien droite à l'arrêt, la roue mémorise l'angle actuel comme zéro.
struct NosfetLevelView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var started = false

    private var status: Int? { NosfetField.levelCalib.value(ble.nosfetConfig) }

    var body: some View {
        List {
            Section {
                LabeledContent("Angle actuel", value: String(format: "%.1f°", ble.data.pitchAngle))
                if started {
                    Text(status == 2 ? "Calibrage terminé ✓" : "Calibrage en cours… garde la roue immobile.")
                        .foregroundStyle(status == 2 ? .green : .orange)
                }
            } footer: {
                Text("Pose la roue à l'arrêt, pédales bien à l'horizontale (contre un mur ou sur un support), puis lance le calibrage.")
            }
            Section {
                Button {
                    started = true
                    ble.nosfetWrite([NosfetField.levelCalib.rawValue: 1])
                } label: { Label("Lancer le calibrage", systemImage: "scope") }
                .disabled(abs(ble.data.speed) > 0.5 || ble.state != .connected)
            }
        }
        .themedList()
        .navigationTitle("Calibrage du niveau")
    }
}

/// Réglages avancés (menu atelier) : vitesse (seulement débridé au casque), alertes, PWM,
/// assistance, correction de tension, fin de charge.
struct NosfetExpertView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var pending: [Int: Int] = [:]

    var body: some View {
        List {
            if !ble.isLdAp || ble.nosfetConfig == nil {
                Section {
                    Text(ble.isLdAp ? "Lecture des réglages…" : "Connecte une roue Leaperkim ou Nosfet récente.").foregroundStyle(.secondary)
                    if ble.isLdAp { Button("Relire") { ble.nosfetRequestConfig() } }
                }
            } else {
                let locked = ble.isLimited || ble.isPermanentlyLimited
                Section {
                    if locked {
                        LabeledContent("Vitesse max", value: "Bridée à \(ble.restrictedTarget) km/h")
                    } else {
                        NosfetStepper(title: "Vitesse max (tiltback)", field: .tiltBack, range: 10...120, unit: " km/h", pending: $pending)
                        Toggle("Mode haute vitesse", isOn: Binding(
                            get: { (pending[NosfetField.highSpeed.rawValue] ?? NosfetField.highSpeed.value(ble.nosfetConfig) ?? 0) == 1 },
                            set: { pending[NosfetField.highSpeed.rawValue] = $0 ? 1 : 0 }))
                    }
                } header: { Text("Vitesse") } footer: {
                    Text("Réglables seulement quand le casque a débridé la roue. Au rebridage, le mode haute vitesse est coupé et la roue revient à 25 km/h.")
                }
                Section {
                    NosfetStepper(title: "Alerte de vitesse", field: .alertSpeed, range: 10...(locked ? max(10, ble.restrictedTarget) : 120), unit: " km/h", pending: $pending)
                    NosfetStepper(title: "Alerte PWM", field: .highPWM, range: 30...100, step: 5, unit: " %", pending: $pending)
                    NosfetStepper(title: "Alerte surtension", field: .overVolt, range: 80...125, step: 5, unit: " %", pending: $pending)
                } header: { Text("Alertes") }
                Section {
                    NosfetStepper(title: "Assistance à l'accélération", field: .accelAssist, range: 0...100, step: 5, unit: " %", pending: $pending)
                    NosfetStepper(title: "Intensité du sprint", field: .sprint, range: 0...100, step: 5, unit: " %", pending: $pending)
                    NosfetStepper(title: "Correction de tension", field: .voltCorrection, range: -15...15, unit: " V", scale: 0.1, pending: $pending)
                } header: { Text("Moteur") }
                Section {
                    NosfetStepper(title: "Surplus de fin de charge", field: .chargeOffset, range: 0...120, unit: " V", scale: 0.1, pending: $pending)
                    if let base = NosfetField.chargeBase.value(ble.nosfetConfig), base > 0 {
                        let off = pending[NosfetField.chargeOffset.rawValue] ?? NosfetField.chargeOffset.value(ble.nosfetConfig) ?? 0
                        LabeledContent("Tension de fin de charge", value: String(format: "%.1f V", Double(base) + Double(off) / 10))
                    }
                } header: { Text("Charge") } footer: {
                    Text("Ne dépasse jamais la tension maximale des cellules (4,2 V × nombre de cellules en série).")
                }
                Section { NosfetApplyRow(pending: $pending) }
            }
        }
        .themedList()
        .navigationTitle("Nosfet avancé")
        .onAppear { ble.nosfetRequestConfig() }
    }
}

/// Toutes les fonctions de l'appli officielle Nosfet, regroupées dans le menu atelier.
struct NosfetHubView: View {
    @EnvironmentObject var ble: BLEManager
    var body: some View {
        List {
            Section {
                NavigationLink { NosfetSettingsView() } label: { Label("Réglages de conduite et de la roue", systemImage: "slider.horizontal.3") }
                NavigationLink { NosfetExpertView() } label: { Label("Vitesse, alertes, moteur et charge", systemImage: "gauge.with.dots.needle.67percent") }
                NavigationLink { NosfetLevelView() } label: { Label("Calibrage du niveau (gyroscope)", systemImage: "level") }
                NavigationLink { NosfetOTAView() } label: { Label("Mise à jour du firmware", systemImage: "arrow.down.app") }
                NavigationLink { EventLogView() } label: { Label("Journal d'erreurs de la roue", systemImage: "list.bullet.rectangle") }
                NavigationLink { BatteryCellsView() } label: { Label("Cellules de la batterie", systemImage: "battery.100percent") }
                NavigationLink { NosfetDataView() } label: { Label("Données internes (ingénieur)", systemImage: "waveform.path.ecg") }
                Button { ble.nosfetSetTime() } label: { Label("Mettre la roue à l'heure", systemImage: "clock.arrow.circlepath") }
            } footer: {
                Text("Toutes les fonctions de l'appli officielle de la roue. Les réglages de vitesse ne s'ouvrent que quand le casque a débridé la roue.")
            }
        }
        .themedList()
        .navigationTitle(ble.ldApBrand)
        .onAppear { ble.nosfetRequestConfig() }
    }
}

/// Toutes les mesures envoyées par la roue, y compris celles réservées aux ingénieurs dans l'appli officielle.
struct NosfetDataView: View {
    @EnvironmentObject var ble: BLEManager
    private func row(_ t: LocalizedStringKey, _ v: Double?, _ f: String) -> some View {
        LabeledContent(t, value: v.map { String(format: f, $0) } ?? "—")
    }
    var body: some View {
        let d = ble.data
        List {
            Section("Batterie") {
                row("Tension", d.voltage, "%.1f V")
                row("Courant batterie", d.batteryCurrent, "%.1f A")
                row("Charge (BMS de la roue)", d.bmsSOC, "%.0f %%")
                row("Courant de charge", d.chargeCurrent, "%.1f A")
                if let c = d.bmsCurrents, c.count == 2 {
                    row("Courant BMS gauche", c[0], "%.1f A")
                    row("Courant BMS droit", c[1], "%.1f A")
                }
                LabeledContent("En charge", value: d.isCharging ? String(localized: "Oui") : String(localized: "Non"))
            }
            Section("Moteur") {
                row("Vitesse", d.speed, "%.1f km/h")
                row("Courant moteur", d.phaseCurrent, "%.1f A")
                row("Pic de courant moteur", d.phasePeak, "%.1f A")
                row("PWM", d.pwm, "%.1f %%")
                row("Température MOSFET", d.mosTemp, "%.1f °C")
                row("Température de la puce", d.chipTemp, "%.1f °C")
                row("Température du gyroscope", d.temperature, "%.1f °C")
            }
            Section("Équilibre") {
                row("Angle des pédales", d.pitchAngle, "%.1f°")
                row("Inclinaison latérale", d.rollAngle, "%.1f°")
            }
            Section("Limites lues dans la roue") {
                row("Vitesse max (tiltback)", d.speedLimitKnown ? d.speedLimit : nil, "%.0f km/h")
                row("Alerte de vitesse", d.speedAlert > 0 ? d.speedAlert : nil, "%.0f km/h")
            }
            Section("Divers") {
                row("Prise USB (tension)", d.usbVoltage, "%.1f V")
                row("Prise USB (courant)", d.usbCurrent, "%.2f A")
                row("Trajet", d.tripDistance, "%.2f km")
                row("Total", d.totalDistance, "%.1f km")
                LabeledContent("Firmware", value: NosfetOTA.displayVersion(raw: d.firmwareRaw) ?? "—")
            }
            if let cfg = ble.nosfetConfig {
                Section("Réglages bruts (24 octets)") {
                    Text(cfg.map { String(format: "%02X", $0) }.joined(separator: " ")).font(.caption.monospaced())
                }
            }
        }
        .themedList()
        .navigationTitle("Données internes")
    }
}
