import SwiftUI

/// Réglages Kingsong repris de l'appli officielle (décompilée). Pour l'instant : calibrage des pédales,
/// une commande sûre et sans paramètre. Les autres réglages (effets lumineux, ratio, paramètres moteur)
/// sont identifiés mais leurs valeurs restent à confirmer — ajoutés au cas par cas.
struct KingsongSettingsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var message: String?

    var body: some View {
        List {
            if !ble.isKingsong {
                Section { Text("Connecte une roue Kingsong.").foregroundStyle(.secondary) }
            } else {
                Section {
                    Button {
                        ble.kingsongCalibrate()
                        message = "Calibrage envoyé"
                    } label: { Label("Calibrer l'horizontale des pédales", systemImage: "level") }
                    .disabled(abs(ble.data.speed) > 0.5)
                } header: { Text("Pédales") } footer: {
                    Text("Roue à l'arrêt, pédales bien à l'horizontale (sur la béquille ou contre un mur), puis lance le calibrage.")
                }
                if let p = ble.kingsongProto {
                    Section {
                        Button("Phare : allumer") { ble.kingsongRun(p.lightsToggle(true)); message = "Phare ON envoyé" }
                        Button("Phare : éteindre") { ble.kingsongRun(p.lightsToggle(false)); message = "Phare OFF envoyé" }
                        Button("Stroboscope") { ble.kingsongRun(p.strobeMode(1)); message = "Strobe envoyé" }
                        Button("Musique de la roue : activer") { ble.kingsongRun(p.musicMode(true)); message = "Musique ON envoyé" }
                        Button("Musique de la roue : couper") { ble.kingsongRun(p.musicMode(false)); message = "Musique OFF envoyé" }
                        Button("Volume +") { ble.kingsongRun(p.volumeUp()); message = "Volume + envoyé" }
                        Button("Volume −") { ble.kingsongRun(p.volumeDown()); message = "Volume − envoyé" }
                    } header: { Text("Éclairage et son") } footer: {
                        Text("Décodé de DarknessBot. À vérifier sur une Kingsong à l'atelier.")
                    }
                    Section {
                        Button("Antivol : verrouiller") { ble.kingsongRun(p.lockCommandsKS(true)); message = "Verrou ON envoyé" }
                        Button("Antivol : déverrouiller") { ble.kingsongRun(p.lockCommandsKS(false)); message = "Verrou OFF envoyé" }
                        Button("Éteindre la roue", role: .destructive) { ble.kingsongRun(p.turnOffCommands()); message = "Extinction envoyée" }
                    } header: { Text("Antivol et extinction") }
                    Section {
                        Button("Mode d'éclairage suivant") { ble.kingsongRun(p.lightsEffect(1)); message = "Mode éclairage envoyé" }
                        Button("Égaliseur : mode suivant") { ble.kingsongRun(p.equalizer(1)); message = "Égaliseur envoyé" }
                        Button("Bandeau en rouge") { ble.kingsongRun(p.lightsColor(r: 255, g: 0, b: 0)); message = "Rouge envoyé" }
                        Button("Bandeau en bleu") { ble.kingsongRun(p.lightsColor(r: 0, g: 0, b: 255)); message = "Bleu envoyé" }
                        Button("Bandeau en blanc") { ble.kingsongRun(p.lightsColor(r: 255, g: 255, b: 255)); message = "Blanc envoyé" }
                    } header: { Text("Effets lumineux (à vérifier)") } footer: {
                        Text("Couleurs RGB et égaliseur décodés de DarknessBot ; le format exact reste à confirmer sur une roue.")
                    }
                }
                if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .themedList()
        .navigationTitle("Réglages Kingsong")
    }
}
