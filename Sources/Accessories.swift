import AVFoundation
import CoreBluetooth
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - Volume système (réglage du volume depuis l'appli)

/// iOS ne permet de changer le volume qu'à travers le curseur caché d'un MPVolumeView.
@MainActor
final class SystemVolume {
    static let shared = SystemVolume()
    private let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
    /// Vrai pendant que l'appli change elle-même le volume (pour que le bouton guidon l'ignore).
    private(set) var adjusting = false

    private var slider: UISlider? {
        if view.superview == nil,
           let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
            view.alpha = 0.01
            window.addSubview(view)
        }
        return view.subviews.compactMap { $0 as? UISlider }.first
    }

    var current: Float { AVAudioSession.sharedInstance().outputVolume }

    func set(_ value: Float) {
        guard let s = slider else { return }
        adjusting = true
        s.value = max(0, min(1, value))
        s.sendActions(for: .valueChanged)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.adjusting = false }
    }
}

// MARK: - Volume des annonces selon la vitesse

enum AutoVolume {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "autoVoiceVolume") as? Bool ?? true }

    /// Monte le volume avant une annonce quand le vent couvre la voix (jamais baissé).
    @MainActor
    static func beforeAnnouncement() {
        guard enabled else { return }
        let speed = abs(BLEManager.shared.data.speed)
        let target = Float(min(1, 0.45 + speed / 30 * 0.55))      // 45 % à l'arrêt → 100 % à 30 km/h
        if SystemVolume.shared.current + 0.05 < target { SystemVolume.shared.set(target) }
    }
}

// MARK: - Bouton guidon (télécommande selfie Bluetooth ou bouton Flic)

/// Les télécommandes selfie Bluetooth (2-3 €) envoient « volume + ». On écoute le volume :
/// 1 appui = klaxon, 2 appuis rapides = phare, 3 appuis = parler à l’intercom. Le volume est remis à sa valeur juste après.
@MainActor
final class HandlebarButton: ObservableObject {
    static let shared = HandlebarButton()

    @AppStorage("handlebarButton") var enabled = false { didSet { enabled ? start() : stop() } }
    @Published private(set) var lastPress: String?
    private var observation: NSKeyValueObservation?
    private var reference: Float = 0.5
    private var presses = 0
    private var pending: DispatchWorkItem?
    private var lightOn = false

    func start() {
        guard enabled, observation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true)
        reference = session.outputVolume
        // Garder une marge des deux côtés pour toujours détecter un changement
        if reference > 0.9 || reference < 0.1 { SystemVolume.shared.set(0.5); reference = 0.5 }
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            Task { @MainActor in self?.volumeChanged(v) }
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
    }

    private func volumeChanged(_ v: Float) {
        guard !SystemVolume.shared.adjusting else { reference = v; return }
        guard abs(v - reference) > 0.01 else { return }
        SystemVolume.shared.set(reference)     // on annule le changement de volume
        presses += 1
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fire() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    private func fire() {
        let n = presses
        presses = 0
        if n >= 4 {
            Panic.shared.trigger()
            lastPress = "Alerte panique"
        } else if n == 3 {
            Intercom.shared.toggleTalk()
            lastPress = Intercom.shared.pushed ? "Intercom : tu parles" : "Intercom"
        } else if n == 2 {
            lightOn.toggle()
            BLEManager.shared.setLight(lightOn ? .on : .off)
            lastPress = lightOn ? "Phare allumé" : "Phare éteint"
        } else {
            HornPlayer.shared.horn()
            lastPress = "Klaxon"
        }
    }
}

// MARK: - Radar arrière Garmin Varia

/// Se connecte au radar Varia (RTL515, RCT715…) et prévient quand un véhicule arrive par l'arrière.
/// Trame radar : 1 octet d'en-tête puis 3 octets par véhicule (identifiant, distance en m, vitesse).
final class VariaRadar: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = VariaRadar()

    static let service = CBUUID(string: "6A4E3200-667B-11E3-949A-0800200C9A66")
    static let radarData = CBUUID(string: "6A4E3203-667B-11E3-949A-0800200C9A66")

    struct Threat: Identifiable, Hashable { var id: Int; var distance: Int; var speed: Int }

    @AppStorage("variaEnabled") var enabled = false { didSet { enabled ? start() : stop() } }
    @Published private(set) var connected = false
    @Published private(set) var threats: [Threat] = []
    @Published private(set) var deviceName: String?

    private var central: CBCentralManager?
    private var radar: CBPeripheral?
    private var known: Set<Int> = []
    private var lastClose = Date.distantPast

    func start() {
        guard enabled else { return }
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionRestoreIdentifierKey: "lynxdash.varia"])
        } else if central?.state == .poweredOn, radar == nil {
            scan()
        }
    }

    func stop() {
        central?.stopScan()
        if let r = radar { central?.cancelPeripheralConnection(r) }
        radar = nil
        connected = false
        threats = []
    }

    private func scan() {
        guard let c = central else { return }
        if let id = UserDefaults.standard.string(forKey: "variaID").flatMap(UUID.init(uuidString:)),
           let p = c.retrievePeripherals(withIdentifiers: [id]).first {
            connect(p); return
        }
        if let p = c.retrieveConnectedPeripherals(withServices: [Self.service]).first { connect(p); return }
        c.scanForPeripherals(withServices: [Self.service])
    }

    private func connect(_ p: CBPeripheral) {
        radar = p
        p.delegate = self
        central?.stopScan()
        central?.connect(p)
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let p = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            radar = p; p.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, enabled { scan() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected = true
        deviceName = peripheral.name
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "variaID")
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connected = false
        threats = []
        if enabled { central.connect(peripheral) }      // reconnexion dès que le radar revient
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if enabled { central.connect(peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] where s.uuid == Self.service {
            peripheral.discoverCharacteristics([Self.radarData], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] where c.uuid == Self.radarData {
            peripheral.setNotifyValue(true, for: c)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let v = characteristic.value, v.count >= 1 else { return }
        let b = [UInt8](v)
        var list: [Threat] = []
        var i = 1
        while i + 2 < b.count {
            list.append(Threat(id: Int(b[i]), distance: Int(b[i + 1]), speed: Int(b[i + 2])))
            i += 3
        }
        update(list)
    }

    private func update(_ list: [Threat]) {
        threats = list.sorted { $0.distance < $1.distance }
        let ids = Set(list.map(\.id))
        let newOnes = ids.subtracting(known)
        known = ids
        // Nouveau véhicule : 2 bips + annonce
        if !newOnes.isEmpty {
            Beeper.shared.beep(frequency: 1200, duration: 0.12)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { Beeper.shared.beep(frequency: 1200, duration: 0.12) }
            let n = list.count
            VoiceAnnouncer.shared.speak(n > 1 ? "\(n) véhicules derrière" : "Véhicule derrière", urgent: true)
            PhoneWatchBridge.shared.sendAlert(n > 1 ? "🚗 \(n) véhicules derrière" : "🚗 Véhicule derrière")
        }
        // Très proche et rapide : bip aigu répété
        if let near = threats.first, near.distance <= 20, Date().timeIntervalSince(lastClose) > 3 {
            lastClose = Date()
            Beeper.shared.beep(frequency: 1800, duration: 0.3)
        }
    }
}

// MARK: - Écran Accessoires

struct AccessoriesView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var radar = VariaRadar.shared
    @ObservedObject private var button = HandlebarButton.shared
    @AppStorage("autoVoiceVolume") private var autoVolume = true

    var body: some View {
        List {
            Section {
                Toggle("Radar arrière Garmin Varia", isOn: $radar.enabled)
                if radar.enabled {
                    LabeledContent("État", value: radar.connected ? "Connecté\(radar.deviceName.map { " · \($0)" } ?? "")" : "Recherche du radar…")
                    if radar.threats.isEmpty {
                        Text(radar.connected ? "Rien derrière toi" : "Allume le radar").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(radar.threats) { t in
                        Label("Véhicule à \(t.distance) m", systemImage: "car.rear.fill")
                            .foregroundStyle(t.distance <= 20 ? Theme.ember : Theme.gold)
                    }
                }
            } header: {
                Text("Radar")
            } footer: {
                Text("Quand un véhicule arrive par l'arrière : 2 bips, annonce vocale et alerte sur la montre. Bip aigu s'il est à moins de 20 m. Le radar ne doit pas être connecté en même temps à un compteur Garmin.")
            }

            Section {
                Toggle("Bouton au guidon", isOn: $button.enabled)
                if let p = button.lastPress { LabeledContent("Dernier appui", value: p) }
            } header: {
                Text("Bouton guidon")
            } footer: {
                Text("Fixe une télécommande selfie Bluetooth au guidon et associe-la dans Réglages → Bluetooth. 1 appui = klaxon, 2 appuis rapides = phare. Bouton Flic : dans l'appli Flic, choisis l'action Raccourcis puis « Klaxonner » ou « Phare ».")
            }

            Section {
                Toggle("SOS lumineux après une chute (la nuit)", isOn: Binding(get: { LightSOS.shared.enabled }, set: { LightSOS.shared.enabled = $0 }))
            } footer: {
                Text("Si une chute est détectée la nuit, le phare de la roue clignote en SOS (· · · — — — · · ·) jusqu'à « Je vais bien », 15 min maximum. Nécessite la détection de chute activée.")
            }
            Section {
                Toggle("Volume des annonces selon la vitesse", isOn: $autoVolume)
            } footer: {
                Text("Plus tu roules vite, plus les annonces vocales sont fortes pour couvrir le vent (le volume n'est jamais baissé).")
            }

            Section {
                Label("« Dis Siri, klaxonne avec LynxDash »", systemImage: "speaker.wave.3.fill")
                Label("« Dis Siri, allume le phare avec LynxDash »", systemImage: "lightbulb.fill")
                Label("« Dis Siri, batterie de la roue avec LynxDash »", systemImage: "battery.75percent")
                Label("« Dis Siri, signale un danger avec LynxDash »", systemImage: "exclamationmark.triangle.fill")
            } header: {
                Text("Commandes Siri")
            } footer: {
                Text("Fonctionne aussi depuis l'Apple Watch et les AirPods / le casque, sans toucher le téléphone.")
            }
        }
        .themedList()
        .navigationTitle("Accessoires")
    }
}
