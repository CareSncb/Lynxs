import SwiftUI

/// Réglages des roues Begode / Gotway / Extreme Bull, d'après l'appli officielle Begode (décompilée).
/// Tout est envoyé en clair à la roue. Les réglages touchant la sécurité restent dans le menu atelier ;
/// la vitesse max reste gérée par le bridage 25 km/h de l'appli.
struct BegodeSettingsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var volume = 5
    @State private var powerAlarm = 80
    @State private var ambient = 0
    @State private var angle = 5
    @State private var bridge = 0
    @State private var weak = 0
    @State private var tiltClose = 0
    @State private var current = 5
    @State private var tiltGear = 0
    @State private var ratio = 60
    @State private var alarmLevel = 2
    @State private var message: String?

    private func run(_ cmds: [WheelCommand], _ label: String) {
        ble.begodeSend(cmds)
        message = "\(label) envoyé"
    }
    private var bp: BegodeProtocol? { ble.begodeProto }

    var body: some View {
        List {
            if !ble.isBegode {
                Section { Text("Connecte une roue Begode, Gotway ou Extreme Bull.").foregroundStyle(.secondary) }
            } else {
                Section {
                    Stepper("Volume du buzzer : \(volume)", value: $volume, in: 1...9)
                    Button("Appliquer le volume") { if let p = bp { run(p.begodeBeeperVolume(volume), "Volume") } }
                    Picker("Alarme de puissance", selection: $powerAlarm) {
                        ForEach(Array(stride(from: 50, through: 90, by: 5)), id: \.self) { Text("\($0) %").tag($0) }
                    }
                    Button("Appliquer l'alarme de puissance") { if let p = bp { run(p.begodePowerAlarm(powerAlarm), "Alarme de puissance") } }
                    Picker("Niveaux d'alarme", selection: $alarmLevel) {
                        Text("1re coupée").tag(0); Text("2e coupée").tag(1); Text("Toutes actives").tag(2)
                    }
                    Button("Appliquer les alarmes") { if let p = bp { run(p.begodeAlarmLevel(alarmLevel), "Alarmes") } }
                } header: { Text("Alarmes et son") }

                Section {
                    Stepper("Mode d'ambiance : \(ambient)", value: $ambient, in: 0...9)
                    Button("Appliquer l'ambiance") { if let p = bp { run(p.begodeAmbientMode(ambient), "Ambiance") } }
                } header: { Text("Éclairage") }

                Section {
                    Stepper("Compensation d'angle : \(angle)", value: $angle, in: 0...9)
                    Button("Appliquer la compensation") { if let p = bp { run(p.begodeAngleCompensation(angle), "Compensation d'angle") } }
                    Stepper("Fermeture du tilt : \(tiltClose)", value: $tiltClose, in: 0...9)
                    Button("Appliquer la fermeture du tilt") { if let p = bp { run(p.begodeTiltClose(tiltClose), "Fermeture du tilt") } }
                    Picker("Palier d'arrêt en tilt", selection: $tiltGear) {
                        Text("Palier 1").tag(0); Text("Palier 2").tag(1); Text("Palier 3").tag(2)
                    }
                    Button("Appliquer le palier") { if let p = bp { run(p.begodeTiltShutdownGear(tiltGear), "Palier de tilt") } }
                    Button("Calibrer les pédales (roue à l'arrêt, bien droite)") { if let p = bp { run(p.begodeCalibrate(), "Calibrage") } }
                        .disabled(abs(ble.data.speed) > 0.5)
                } header: { Text("Pédales et tilt") }

                Section {
                    Stepper("Limite de courant : \(current)", value: $current, in: 0...9)
                    Button("Appliquer la limite de courant") { if let p = bp { run(p.begodeCurrentLimit(current), "Limite de courant") } }
                    Stepper("Désaturation (aimant faible) : \(weak)", value: $weak, in: 0...9)
                    Button("Appliquer la désaturation") { if let p = bp { run(p.begodeWeakMagnetic(weak), "Désaturation") } }
                    Stepper("Réglage « bridge » : \(bridge)", value: $bridge, in: 0...9)
                    Button("Appliquer le bridge") { if let p = bp { run(p.begodeBridge(bridge), "Bridge") } }
                    Picker("Ratio de réduction", selection: $ratio) {
                        Text("60").tag(60); Text("48").tag(48); Text("45").tag(45)
                    }
                    Button("Appliquer le ratio") { if let p = bp { run(p.begodeReductionRatio(ratio), "Ratio de réduction") } }
                } header: { Text("Moteur (atelier)") } footer: {
                    Text("Ces réglages modifient le comportement du moteur. La vitesse maximale reste fixée par le bridage 25 km/h de l'appli.")
                }

                Section {
                    Button("Coupure de frein : activer") { if let p = bp { run(p.begodeBrakeCutoff(true), "Coupure de frein ON") } }
                    Button("Coupure de frein : désactiver") { if let p = bp { run(p.begodeBrakeCutoff(false), "Coupure de frein OFF") } }
                    Button("Basculer le mode de conduite") { if let p = bp { run(p.begodeRunModeSwitch(), "Mode de conduite") } }
                    Button("Afficher en km/h") { if let p = bp { run(p.begodeUnits(miles: false), "km/h") } }
                    Button("Afficher en miles") { if let p = bp { run(p.begodeUnits(miles: true), "miles") } }
                } header: { Text("Divers") }

                Section {
                    NavigationLink { BegodeOTAView() } label: { Label("Mise à jour du firmware", systemImage: "arrow.down.app") }
                } header: { Text("Firmware") }

                if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .themedList()
        .navigationTitle("Réglages Begode")
    }
}
