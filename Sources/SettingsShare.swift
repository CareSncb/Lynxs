import SwiftUI
import VisionKit

// MARK: - Partage de réglages par QR code
//
// Alarmes, annonces vocales, klaxon, son moteur, profils de conduite… dans un QR code à
// scanner par un ami, un client ou une autre roue. Jamais : bridage, code atelier, casque,
// contact d'urgence, club, ni rien de personnel.

enum SettingsShare {
    static let prefix = "LXD1:"

    /// Réglages partageables (clé → libellé).
    static let keys: [(String, String)] = [
        ("speedAlarm", "Alarme vitesse"), ("pwmAlarm", "Alarme PWM"), ("marginAlarm", "Marge de sécurité"),
        ("currentAlarm", "Alarme courant"), ("tempAlert", "Alerte température"), ("alarmBeeps", "Bips d'alarme"),
        ("topSpeedAtFull", "Vitesse max à pleine charge"),
        ("voiceEnabled", "Annonces vocales"), ("voiceInterval", "Intervalle des annonces"), ("voiceBattery", "Annonce batterie"),
        ("voicePWM", "Annonce PWM"), ("autoVoiceVolume", "Volume selon la vitesse"),
        ("hornMode", "Klaxon"), ("autoLight", "Phare automatique"),
        ("engineSound", "Son moteur"), ("engineStyle", "Style du son moteur"), ("engineVolume", "Volume du son moteur"),
        ("watchPWMAlerts", "Alertes PWM sur la montre"), ("weatherAlerts", "Alertes météo"), ("rainAlert", "Alerte pluie"),
        ("winterMode", "Mode hiver"), ("hazardAuto", "Détection des chocs"), ("pedZonesAnnounce", "Annonce des zones piétonnes"),
        ("surfaceAutoPedals", "Pédales auto sur pavés"), ("surfaceNormalPedals", "Pédales sur route lisse"),
        ("kwhPrice", "Prix du kWh"),
    ]

    static func export(includeProfiles: Bool) -> String {
        var dict: [String: Any] = [:]
        let d = UserDefaults.standard
        for (k, _) in keys { if let v = d.object(forKey: k), v is Bool || v is NSNumber || v is String { dict[k] = v } }
        if includeProfiles, let p = d.data(forKey: "rideProfiles") { dict["rideProfiles"] = p.base64EncodedString() }
        let json = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
        return prefix + json.base64EncodedString()
    }

    static func decode(_ text: String) -> [String: Any]? {
        guard text.hasPrefix(prefix), let data = Data(base64Encoded: String(text.dropFirst(prefix.count))),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let allowed = Set(keys.map(\.0) + ["rideProfiles"])
        return obj.filter { allowed.contains($0.key) }
    }

    static func apply(_ dict: [String: Any]) {
        let d = UserDefaults.standard
        for (k, v) in dict {
            if k == "rideProfiles", let s = v as? String, let data = Data(base64Encoded: s),
               let p = try? JSONDecoder().decode([RideProfile].self, from: data), !p.isEmpty {
                ProfileManager.shared.profiles = p
            } else if k == "speedAlarm", let x = v as? Double {
                BLEManager.shared.speedAlarm = x
            } else if k == "pwmAlarm", let x = v as? Double {
                BLEManager.shared.pwmAlarm = x
            } else {
                d.set(v, forKey: k)
            }
        }
    }

    static func label(_ key: String) -> String { key == "rideProfiles" ? "Profils de conduite" : (keys.first { $0.0 == key }?.1 ?? key) }
}

struct SettingsShareView: View {
    @State private var includeProfiles = true
    @State private var scanning = false
    @State private var received: [String: Any]?
    @State private var done = false

    var body: some View {
        List {
            Section {
                Toggle("Inclure les profils de conduite", isOn: $includeProfiles)
                if let img = PDFKitLite.qr(SettingsShare.export(includeProfiles: includeProfiles), size: 600) {
                    Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                        .padding().background(Color.white).clipShape(RoundedRectangle(cornerRadius: 14))
                }
            } header: {
                Text("Mes réglages")
            } footer: {
                Text("Fais scanner ce QR code avec LynxDash sur un autre iPhone. Il contient les alarmes, annonces, klaxon, son moteur et profils, jamais le bridage, le code atelier, ton contact d'urgence ni ton club.")
            }
            Section {
                Button { scanning = true } label: { Label("Scanner les réglages d'un autre", systemImage: "qrcode.viewfinder").bold() }
                    .disabled(!DataScannerViewController.isSupported)
                if done { Label("Réglages appliqués ✓", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
        }
        .themedList()
        .navigationTitle("Partager mes réglages")
        .sheet(isPresented: $scanning) {
            QRScanner { text in
                if let d = SettingsShare.decode(text) { received = d; scanning = false }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: Binding(get: { received != nil }, set: { if !$0 { received = nil } })) {
            NavigationStack {
                List {
                    Section("Ces réglages vont être remplacés") {
                        ForEach(Array((received ?? [:]).keys).sorted(), id: \.self) { k in
                            LabeledContent(SettingsShare.label(k), value: k == "rideProfiles" ? "✓" : "\(received?[k] ?? "")")
                        }
                    }
                    Button("Appliquer") {
                        if let r = received { SettingsShare.apply(r) }
                        received = nil
                        done = true
                    }
                    .bold()
                }
                .navigationTitle("Réglages reçus")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Annuler") { received = nil } } }
            }
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                           qualityLevel: .balanced, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let b) = item, let s = b.payloadStringValue { onCode(s) }
            }
        }
    }
}
