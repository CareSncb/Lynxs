import SwiftUI
import UIKit

// MARK: - Verrouillage automatique de proximité
//
// Quand tu t'éloignes de la roue garée (signal Bluetooth qui faiblit), elle se verrouille ;
// quand tu reviens, elle se déverrouille. Uniquement roue à l'arrêt depuis au moins 10 s.
// Commande de verrouillage disponible sur les InMotion récentes (P6, V12, V13, V14…), d'après WheelLog.

final class ProximityLock: ObservableObject {
    static let shared = ProximityLock()

    @AppStorage("proximityLock") var enabled = false
    @AppStorage("proximityLockThreshold") var threshold = -82.0
    @Published private(set) var rssi: Double?
    @Published private(set) var locked = false

    private var stoppedSince: Date?
    private var farSince: Date?
    private var nearSince: Date?
    private var lastRead = Date.distantPast

    func ingest(_ d: WheelData, manager: BLEManager) {
        let now = Date()
        if abs(d.speed) >= 1 { stoppedSince = nil } else if stoppedSince == nil { stoppedSince = now }
        guard enabled, manager.supportsLock else { return }
        if now.timeIntervalSince(lastRead) >= 1.5 {
            lastRead = now
            manager.readSignal()
        }
    }

    func signal(_ value: Int, manager: BLEManager) {
        guard value < 0 else { return }
        rssi = rssi.map { $0 * 0.7 + Double(value) * 0.3 } ?? Double(value)
        guard enabled, manager.supportsLock, let r = rssi else { return }
        let now = Date()
        if !locked {
            nearSince = nil
            // Loin depuis 8 s ET roue immobile depuis au moins 10 s
            if r < threshold {
                if farSince == nil { farSince = now }
                if let f = farSince, now.timeIntervalSince(f) >= 8,
                   let s = stoppedSince, now.timeIntervalSince(s) >= 10,
                   manager.setLock(true) {
                    locked = true
                    SafetyMonitor.shared.notify(title: "🔒 Roue verrouillée", body: "Tu t'es éloigné de \(manager.connectedName ?? "ta roue"). Elle se déverrouille quand tu reviens.")
                }
            } else {
                farSince = nil
            }
        } else {
            farSince = nil
            // Proche (signal nettement plus fort que le seuil) depuis 3 s
            if r > threshold + 12 {
                if nearSince == nil { nearSince = now }
                if let n = nearSince, now.timeIntervalSince(n) >= 3 { unlock(manager) }
            } else {
                nearSince = nil
            }
        }
    }

    /// À la reconnexion (retour près de la roue) : déverrouillage.
    func wheelConnected(_ manager: BLEManager) {
        guard locked else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.unlock(manager) }
    }

    func unlock(_ manager: BLEManager) {
        guard manager.setLock(false) else { return }
        locked = false
        nearSince = nil
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        VoiceAnnouncer.shared.speak("Roue déverrouillée")
    }

    func lockNow(_ manager: BLEManager) {
        if manager.setLock(true) { locked = true }
    }
}

struct ProximityLockView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var lock = ProximityLock.shared

    var body: some View {
        List {
            if ble.state == .connected && !ble.supportsLock {
                Section {
                    Text("Cette roue ne permet pas d'être verrouillée à distance. D'après WheelLog, seules les InMotion récentes (P6, V12, V13, V14…) ont cette commande : Leaperkim, Begode, Nosfet et Kingsong ne l'ont pas.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Verrouillage automatique de proximité", isOn: $lock.enabled)
                LabeledContent("État", value: lock.locked ? "🔒 verrouillée" : "déverrouillée")
                LabeledContent("Signal actuel", value: lock.rssi.map { String(format: "%.0f dBm", $0) } ?? "—")
                VStack(alignment: .leading) {
                    Text(String(format: "Verrouiller sous %.0f dBm", lock.threshold))
                    Slider(value: $lock.threshold, in: -95...(-65), step: 1)
                }
                Text("Place-toi à la distance voulue (5 à 10 m) et regarde le signal actuel : règle le seuil juste au-dessus.")
                    .font(.caption).foregroundStyle(.secondary)
            } footer: {
                Text("La roue se verrouille seulement si elle est immobile depuis au moins 10 s et que tu es loin depuis 8 s. Elle se déverrouille quand le signal redevient fort ou quand tu te reconnectes. Jamais en roulant.")
            }
            if ble.supportsLock {
                Section {
                    Button("Verrouiller maintenant", systemImage: "lock.fill") { lock.lockNow(ble) }
                        .disabled(abs(ble.data.speed) >= 1)
                    Button("Déverrouiller", systemImage: "lock.open.fill") { lock.unlock(ble) }
                }
            }
        }
        .themedList()
        .navigationTitle("Verrouillage")
    }
}
