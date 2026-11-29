import SceneKit
import SwiftUI

// MARK: - Cause probable d'un incident (boîte noire)

struct IncidentFinding: Identifiable {
    var id: String { title }
    var title: String
    var detail: String
    var icon: String
    var score: Double            // 0…1 : poids de l'indice
    var color: Color
}

enum IncidentAnalysis {
    static func analyze(_ r: BlackBoxRecord) -> [IncidentFinding] {
        let before = r.samples.filter { $0.t <= 0 && $0.t >= -5 }
        let last2 = r.samples.filter { $0.t <= 0.5 && $0.t >= -2 }
        let after = r.samples.filter { $0.t > 0 && $0.t <= 10 }
        guard !before.isEmpty else { return [] }
        var out: [IncidentFinding] = []
        let cells = Double(max(1, r.cells))

        let peakPWM = last2.compactMap(\.pwm).max()
        let speedBefore = before.map(\.speed).max() ?? 0
        let minCell = before.map(\.voltage).filter { $0 > 0 }.min().map { $0 / cells }
        let restCell = r.samples.filter { $0.t < -20 }.map(\.voltage).max().map { $0 / cells }
        let maxTemp = before.map(\.temp).max() ?? 0
        let maxCurrent = before.map { abs($0.current) }.max() ?? 0

        // Chute brutale de vitesse : pire décélération sur 1 s autour de l'incident
        var worstDecel = 0.0
        let around = r.samples.filter { $0.t >= -3 && $0.t <= 2 }
        for i in 1..<max(1, around.count) {
            let dt = around[i].t - around[i - 1].t
            guard dt > 0 else { continue }
            worstDecel = max(worstDecel, (around[i - 1].speed - around[i].speed) / dt)
        }
        let stoppedAfter = after.filter { $0.t > 2 }.allSatisfy { $0.speed < 2 }
        let keptRiding = after.filter { $0.t > 3 }.count >= 3 && after.filter { $0.t > 3 }.allSatisfy { $0.speed > 5 }

        if let p = peakPWM, p >= 92 {
            out.append(.init(title: "Surcharge (PWM \(Int(p)) %)",
                             detail: "La roue était à la limite de sa puissance juste avant : plus de réserve pour te maintenir (accélération forte, côte, vitesse élevée, batterie basse). C'est la cause n°1 des chutes vers l'avant.",
                             icon: "gauge.with.dots.needle.100percent", score: min(1, (p - 85) / 15), color: Theme.ember))
        }
        if let mc = minCell, mc < 3.25 {
            let sag = restCell.map { $0 - mc } ?? 0
            out.append(.init(title: String(format: "Tension batterie très basse (%.2f V/cellule)", mc),
                             detail: sag > 0.4 ? String(format: "Chute de %.2f V/cellule sous l'effort : batterie faible ou fatiguée, la roue a pu couper pour se protéger.", sag)
                                               : "Batterie presque vide : la puissance disponible était réduite.",
                             icon: "battery.25percent", score: min(1, (3.35 - mc) / 0.3), color: Theme.ember))
        }
        if maxTemp >= 70 {
            out.append(.init(title: String(format: "Surchauffe (%.0f °C)", maxTemp),
                             detail: "Le contrôleur ou le moteur était très chaud : la roue limite ou coupe la puissance pour se protéger.",
                             icon: "thermometer.high", score: min(1, (maxTemp - 60) / 25), color: Theme.ember))
        }
        if worstDecel > 12, (peakPWM ?? 0) < 85, (minCell ?? 4) > 3.3 {
            if maxCurrent < 8 && stoppedAfter {
                out.append(.init(title: "Arrêt brutal du moteur sans surcharge",
                                 detail: "La vitesse s'est effondrée sans effort moteur ni batterie faible : possible coupure de la roue (connecteur, capteur Hall, contrôleur). À faire contrôler à l'atelier.",
                                 icon: "bolt.slash.fill", score: 0.8, color: Theme.ember))
            } else {
                out.append(.init(title: "Arrêt brusque (obstacle ou perte d'équilibre)",
                                 detail: "La roue fonctionnait normalement (pas de surcharge, batterie correcte) : choc contre un obstacle, nid-de-poule ou perte d'équilibre du pilote.",
                                 icon: "figure.fall", score: 0.6, color: Theme.gold))
            }
        }
        if keptRiding {
            out.append(.init(title: "La roue a continué à rouler normalement",
                             detail: "Après l'alerte, tu as continué à rouler : petit incident ou fausse alerte.",
                             icon: "checkmark.circle.fill", score: 0.5, color: .green))
        }
        if out.isEmpty {
            out.append(.init(title: "Pas de cause évidente dans les données",
                             detail: String(format: "Vitesse %.0f km/h, PWM %@, batterie et température normales. Si la roue a coupé, fais-la contrôler à l'atelier.",
                                            speedBefore, peakPWM.map { "\(Int($0)) %" } ?? "inconnu"),
                             icon: "questionmark.circle", score: 0.2, color: .secondary))
        }
        return out.sorted { $0.score > $1.score }
    }
}

struct IncidentAnalysisSection: View {
    let record: BlackBoxRecord

    var body: some View {
        let f = IncidentAnalysis.analyze(record)
        Section {
            ForEach(f) { x in
                VStack(alignment: .leading, spacing: 4) {
                    Label(x.title, systemImage: x.icon).font(.subheadline.bold()).foregroundStyle(x.color)
                    Text(x.detail).font(.caption)
                }
                .padding(.vertical, 2)
            }
            NavigationLink { IncidentReplay3D(record: record) } label: {
                Label("Reconstitution 3D", systemImage: "cube.transparent")
            }
        } header: {
            Text("Cause probable")
        } footer: {
            Text("Analyse automatique des 5 secondes avant et 10 secondes après l'incident. C'est une aide au diagnostic, pas une expertise.")
        }
    }
}

// MARK: - Reconstitution 3D

struct IncidentReplay3D: View {
    let record: BlackBoxRecord
    @State private var t: Double = -10
    @State private var playing = false
    @State private var scene = SCNScene()
    @State private var wheel = SCNNode()
    @State private var body3D = SCNNode()
    @State private var spin: Double = 0
    private let timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

    private var range: ClosedRange<Double> {
        let ts = record.samples.map(\.t)
        return max(-10, ts.min() ?? -10)...min(10, ts.max() ?? 10)
    }

    private func sample(at time: Double) -> BlackBoxSample? {
        let s = record.samples
        guard let i = s.firstIndex(where: { $0.t >= time }) else { return s.last }
        guard i > 0 else { return s.first }
        let a = s[i - 1], b = s[i]
        let k = b.t > a.t ? (time - a.t) / (b.t - a.t) : 0
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * k }
        var m = a
        m.speed = mix(a.speed, b.speed)
        if let p = a.pwm, let q = b.pwm { m.pwm = mix(p, q) }
        m.voltage = mix(a.voltage, b.voltage)
        m.current = mix(a.current, b.current)
        m.temp = mix(a.temp, b.temp)
        if let p = a.pitch, let q = b.pitch { m.pitch = mix(p, q) }
        return m
    }

    var body: some View {
        let s = sample(at: t)
        VStack(spacing: 0) {
            SceneView(scene: scene, pointOfView: nil, options: [.allowsCameraControl, .autoenablesDefaultLighting])
                .frame(maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "t = %+.1f s", t)).font(.headline.monospacedDigit())
                            .foregroundStyle(abs(t) < 0.3 ? Theme.ember : .white)
                        if let s {
                            Text(String(format: "%.0f km/h", s.speed))
                            if let p = s.pwm { Text(String(format: "PWM %.0f %%", p)).foregroundStyle(p > 90 ? Theme.ember : .white) }
                            Text(String(format: "%.1f V · %.0f A", s.voltage, s.current))
                            Text(s.pitch.map { String(format: "Inclinaison %.1f°", $0) } ?? "Inclinaison non transmise par la roue")
                                .font(.caption)
                        }
                    }
                    .font(.subheadline.monospacedDigit())
                    .padding(10)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    .padding()
                }
            VStack {
                Slider(value: $t, in: range)
                HStack {
                    Button { t = range.lowerBound; playing = true } label: { Image(systemName: "backward.end.fill") }
                    Spacer()
                    Button { playing.toggle() } label: { Image(systemName: playing ? "pause.fill" : "play.fill").font(.title) }
                    Spacer()
                    Text("0 s = incident").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
        .navigationTitle("Reconstitution 3D")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: build)
        .onReceive(timer) { _ in
            guard playing else { return }
            // Ralenti ×0,5 autour de l'incident
            let step = abs(t) < 2 ? 1.0 / 60 : 1.0 / 30
            t += step
            if t >= range.upperBound { t = range.upperBound; playing = false }
            update()
        }
        .onChange(of: t) { _, _ in if !playing { update() } }
    }

    private func build() {
        scene.background.contents = UIColor(red: 0.07, green: 0.06, blue: 0.06, alpha: 1)
        // Sol
        let floor = SCNNode(geometry: SCNFloor())
        floor.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.18, alpha: 1)
        floor.position.y = -0.3
        scene.rootNode.addChildNode(floor)
        // Roue : pneu + jante qui tourne
        let tire = SCNNode(geometry: SCNTorus(ringRadius: 0.24, pipeRadius: 0.06))
        tire.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.1, alpha: 1)
        tire.eulerAngles.z = .pi / 2
        let rim = SCNNode(geometry: SCNCylinder(radius: 0.2, height: 0.08))
        rim.geometry?.firstMaterial?.diffuse.contents = UIColor(red: 1, green: 0.45, blue: 0.1, alpha: 1)
        rim.eulerAngles.z = .pi / 2
        wheel.addChildNode(tire); wheel.addChildNode(rim)
        // Coque + pédales (inclinées avec la roue)
        let shell = SCNNode(geometry: SCNBox(width: 0.2, height: 0.62, length: 0.42, chamferRadius: 0.06))
        shell.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.85, alpha: 1)
        shell.position.y = 0.06
        let pedals = SCNNode(geometry: SCNBox(width: 0.5, height: 0.02, length: 0.12, chamferRadius: 0.01))
        pedals.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.3, alpha: 1)
        pedals.position.y = -0.12
        body3D.addChildNode(shell); body3D.addChildNode(pedals)
        let root = SCNNode()
        root.addChildNode(wheel); root.addChildNode(body3D)
        scene.rootNode.addChildNode(root)
        let cam = SCNNode()
        cam.camera = SCNCamera()
        cam.position = SCNVector3(1.6, 0.6, 1.2)
        cam.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cam)
        t = range.lowerBound
        update()
    }

    private func update() {
        guard let s = sample(at: t) else { return }
        // Rotation du pneu selon la vitesse (rayon 0,24 m à l'échelle)
        spin += s.speed / 3.6 / 0.24 / 30
        wheel.eulerAngles.x = Float(spin.truncatingRemainder(dividingBy: 2 * .pi))
        // Inclinaison avant / arrière (pitch) si la roue l'envoie
        body3D.eulerAngles.x = Float((s.pitch ?? 0) * .pi / 180)
        // Couleur de la coque : rouge quand la puissance est à bout
        let p: Double = (s.pwm ?? 0) / 100
        let over: Double = max(0, p - 0.6) * 2.5
        let gb = CGFloat(0.85 * max(0, 1 - over))
        let color = UIColor(red: 0.85, green: gb, blue: gb, alpha: 1)
        body3D.childNodes.first?.geometry?.firstMaterial?.diffuse.contents = color
    }
}
