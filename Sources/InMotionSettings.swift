import SwiftUI

/// Réglages de la P6, décodés depuis DarknessBot (protocole InMotion en clair, non chiffré).
/// Les octets sont validés sur deux commandes connues (klaxon, vitesse max) ; le reste est à
/// confirmer sur la roue. Rien ici ne touche au firmware.
struct InMotionSettingsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var volume = 50
    @State private var brightness = 50
    @State private var gyro = 2
    @State private var riding = 2
    @State private var message: String?

    private func run(_ label: String, _ apply: @escaping (InMotionProtocol) -> Void) {
        ble.inMotionSet(apply); message = "\(label) envoyé"
    }

    var body: some View {
        List {
            if !ble.isInMotion {
                Section { Text("Connecte ta P6.").foregroundStyle(.secondary) }
            } else {
                Section {
                    Button { ble.inMotionSet { $0.imBeep() } ; message = "Bip envoyé" } label: {
                        Label("Tester : faire biper la roue", systemImage: "speaker.wave.2")
                    }
                } header: { Text("Test") } footer: {
                    Text("Commence par ça : si la P6 bipe, toute la trame est bonne et le reste suivra.")
                }

                Section {
                    Stepper("Volume : \(volume) %", value: $volume, in: 0...100, step: 5)
                    Button("Appliquer le volume") { run("Volume") { $0.imSetByte(.volume, volume) } }
                    Stepper("Luminosité écran : \(brightness) %", value: $brightness, in: 0...100, step: 5)
                    Button("Appliquer la luminosité") { run("Luminosité") { $0.imSetByte(.brightness, brightness) } }
                    Button("Phare : allumer") { run("Phare ON") { $0.imSetToggle(.headlight, true) } }
                    Button("Phare : éteindre") { run("Phare OFF") { $0.imSetToggle(.headlight, false) } }
                    Button("Torche : allumer") { run("Torche ON") { $0.imSetToggle(.torch, true) } }
                    Button("Torche : éteindre") { run("Torche OFF") { $0.imSetToggle(.torch, false) } }
                } header: { Text("Confort") }

                Section {
                    Picker("Niveau du gyroscope", selection: $gyro) {
                        ForEach(1...3, id: \.self) { Text("Niveau \($0)").tag($0) }
                    }
                    Button("Appliquer le gyroscope") { run("Gyroscope") { $0.imSetByte(.gyroLevel, gyro) } }
                    Picker("Niveau de conduite", selection: $riding) {
                        ForEach(1...5, id: \.self) { Text("Niveau \($0)").tag($0) }
                    }
                    Button("Appliquer le niveau de conduite") { run("Niveau de conduite") { $0.imSetByte(.ridingLevel, riding) } }
                    Button("Poignée de transport (bascule)") { run("Poignée") { $0.imSetToggle(.handle, true) } }
                    Button("Calibrer les pédales (à l'arrêt, bien droites)") { run("Calibrage") { $0.imCalibrate() } }
                        .disabled(abs(ble.data.speed) > 0.5)
                    Button("Régulateur de vitesse : activer") { run("Régulateur ON") { $0.imSetToggle(.cruiseControl, true) } }
                    Button("Régulateur de vitesse : couper") { run("Régulateur OFF") { $0.imSetToggle(.cruiseControl, false) } }
                    Button("Mode sans échec : activer") { run("Sans échec ON") { $0.imSetToggle(.safeMode, true) } }
                    Button("Mode sans échec : couper") { run("Sans échec OFF") { $0.imSetToggle(.safeMode, false) } }
                } header: { Text("Conduite (atelier)") } footer: {
                    Text("Ces réglages modifient le comportement. La vitesse maximale reste fixée par le bridage 25 km/h.")
                }

                if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .themedList()
        .navigationTitle("Réglages P6")
    }
}
