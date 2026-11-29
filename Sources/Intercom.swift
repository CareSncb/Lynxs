import AVFoundation
import CryptoKit
import MultipeerConnectivity
import SwiftUI

// MARK: - Intercom de groupe (par internet, sans limite de portée)
//
// Voix captée par le micro du casque (Bluetooth), compressée en G.711 μ-law 8 kHz (8 Ko/s),
// chiffrée avec le code du groupe et envoyée par MQTT. Les autres membres l'entendent dans leur
// casque avec environ une demi-seconde de décalage. Mode « appuyer pour parler » ou « mains libres ».

/// Connexion MQTT permanente (abonnement + envoi), avec reconnexion automatique.
final class MQTTStream: NSObject, URLSessionWebSocketDelegate {
    private let url = URL(string: "wss://broker.hivemq.com:8884/mqtt")!
    private var task: URLSessionWebSocketTask?
    private var buffer = Data()
    private var filter = ""
    private var ping: Timer?
    private var wanted = false
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    var onMessage: ((String, Data) -> Void)?
    var onState: ((Bool) -> Void)?

    func connect(filter: String) {
        self.filter = filter
        wanted = true
        open()
    }

    func disconnect() {
        wanted = false
        ping?.invalidate(); ping = nil
        task?.send(.data(Data([0xE0, 0x00]))) { _ in }
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        onState?(false)
    }

    func publish(_ topic: String, _ payload: Data) {
        task?.send(.data(MQTTPublisher.publishPacket(topic: topic, payload: payload, retain: false))) { _ in }
    }

    private func open() {
        buffer = Data()
        let t = session.webSocketTask(with: url, protocols: ["mqtt"])
        task = t
        t.resume()
        t.send(.data(MQTTPublisher.connectPacket(clientID: "lynxdash-ic-\(UUID().uuidString.prefix(8))"))) { _ in }
        receive(t)
        ping?.invalidate()
        ping = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            self?.task?.send(.data(Data([0xC0, 0x00]))) { _ in }
        }
    }

    private func retry() {
        onState?(false)
        task = nil
        guard wanted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.wanted, self.task == nil else { return }
            self.open()
        }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, self.task === t else { return }
            switch result {
            case .success(let m):
                if case .data(let d) = m { self.buffer.append(d) }
                self.parse(t)
                self.receive(t)
            case .failure:
                self.retry()
            }
        }
    }

    private func parse(_ t: URLSessionWebSocketTask) {
        while buffer.count >= 2 {
            let bytes = [UInt8](buffer)
            var multiplier = 1, length = 0, i = 1, complete = false
            while i < bytes.count && i <= 4 {
                let b = Int(bytes[i]); length += (b & 0x7F) * multiplier; multiplier *= 128; i += 1
                if b & 0x80 == 0 { complete = true; break }
            }
            guard complete, bytes.count >= i + length else { return }
            let type = bytes[0] >> 4
            let body = Array(bytes[i..<(i + length)])
            buffer = Data(bytes[(i + length)...])
            switch type {
            case 2:
                if body.count >= 2 && body[1] == 0 {
                    t.send(.data(MQTTFetcher.subscribePacket(filter: filter))) { _ in }
                    onState?(true)
                }
            case 3:
                guard body.count >= 2 else { continue }
                let tlen = Int(body[0]) << 8 | Int(body[1])
                guard body.count >= 2 + tlen else { continue }
                let topic = String(decoding: body[2..<(2 + tlen)], as: UTF8.self)
                onMessage?(topic, Data(body[(2 + tlen)...]))
            default: break
            }
        }
    }
}

/// G.711 μ-law (voix téléphonique, 8 bits par échantillon).
enum MuLaw {
    static func encode(_ s: Int16) -> UInt8 {
        let bias = 0x84, clip = 32635
        var sample = Int(s)
        let sign = sample < 0 ? 0x80 : 0
        if sample < 0 { sample = -sample }
        sample = min(sample, clip) + bias
        var exponent = 7
        var mask = 0x4000
        while exponent > 0 && (sample & mask) == 0 { exponent -= 1; mask >>= 1 }
        let mantissa = (sample >> (exponent + 3)) & 0x0F
        return UInt8(~(sign | (exponent << 4) | mantissa) & 0xFF)
    }

    static let table: [Float] = (0..<256).map { i in
        let u = ~UInt8(i)
        let sign = (u & 0x80) != 0
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        let magnitude = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return Float(sign ? -magnitude : magnitude) / 32768
    }
}

final class Intercom: ObservableObject {
    static let shared = Intercom()

    enum Mode: String, CaseIterable { case push, voice
        var label: String { self == .push ? "Appuyer pour parler" : "Mains libres (détection de voix)" }
    }

    @AppStorage("intercomName") var name = ""
    @AppStorage("intercomGroup") var group = ""
    @AppStorage("intercomMode") var modeRaw = Mode.push.rawValue
    @AppStorage("intercomSensitivity") var sensitivity = 0.5
    @Published private(set) var active = false
    @Published private(set) var online = false
    @Published private(set) var talking = false
    @Published private(set) var speaking: String?
    @Published private(set) var members: [String: Date] = [:]
    @Published var pushed = false { didSet { updateTalking() } }
    @Published private(set) var level: Float = 0

    var mode: Mode { Mode(rawValue: modeRaw) ?? .push }

    private let stream = MQTTStream()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var outBuffer: [UInt8] = []
    private var seq: UInt16 = 0
    private var voiceUntil = Date.distantPast
    private var hello: Timer?
    private var lastSpeakerAt = Date.distantPast
    private let myID = String(UUID().uuidString.prefix(6))

    var code: String {
        let g = group.trimmingCharacters(in: .whitespaces).lowercased()
        let c = g.isEmpty ? Leaderboard.shared.code.trimmingCharacters(in: .whitespaces).lowercased() : g
        return c.isEmpty ? "" : "intercom:" + c
    }
    private var topic: String { "lynxdash/intercom/\(LiveCrypto.channel(for: code))" }
    private var key: SymmetricKey { LiveCrypto.key(for: code) }

    // MARK: Marche / arrêt

    func start() {
        guard !active, !code.isEmpty else { return }
        WatchRemote.shared.stop()
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .voiceChat,
                              options: [.allowBluetooth, .defaultToSpeaker, .duckOthers])
            try s.setPreferredIOBufferDuration(0.005)      // micro lu toutes les 5 ms
            try s.setActive(true)
        } catch { return }
        guard startAudio() else { return }
        active = true
        stream.onState = { [weak self] on in self?.online = on; if on { self?.sendHello() } }
        stream.onMessage = { [weak self] _, data in self?.received(data) }
        stream.connect(filter: topic)
        hello = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.sendHello() }
        direct.start(channel: String(LiveCrypto.channel(for: code).prefix(12)))
        direct.onData = { [weak self] data in DispatchQueue.main.async { self?.received(data) } }
        VoiceAnnouncer.shared.speak("Intercom activé")
    }

    func stop() {
        guard active else { return }
        active = false
        talking = false
        pushed = false
        hello?.invalidate(); hello = nil
        stream.disconnect()
        direct.stop()
        lastSeq = [:]
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        members = [:]
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        WatchRemote.shared.start()
    }

    private func startAudio() -> Bool {
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else { return false }
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        converter = AVAudioConverter(from: inFormat, to: playFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 256, format: inFormat) { [weak self] buf, _ in self?.captured(buf) }
        do { try engine.start() } catch { return false }
        player.play()
        return true
    }

    // MARK: Envoi

    private func captured(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        let ratio = playFormat.sampleRate / buf.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * ratio) + 16) else { return }
        var fed = false
        conv.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        guard let ch = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        let rms = sqrt(sum / Float(max(1, n)))
        DispatchQueue.main.async {
            self.level = rms
            if self.mode == .voice {
                // Seuil réglable ; le vent fait aussi du bruit, d'où un seuil assez haut par défaut
                let threshold = Float(0.01 + (1 - self.sensitivity) * 0.08)
                if rms > threshold { self.voiceUntil = Date().addingTimeInterval(0.9) }
                self.updateTalking()
            }
        }
        guard talking else { outBuffer.removeAll(); return }
        for i in 0..<n { outBuffer.append(MuLaw.encode(Int16(max(-1, min(1, ch[i])) * 32767))) }
        // Paquets de 20 ms : décalage minimal (avant : 200 ms)
        while outBuffer.count >= Self.chunk {
            sendAudio(Array(outBuffer.prefix(Self.chunk)))
            outBuffer.removeFirst(Self.chunk)
        }
    }

    private func updateTalking() {
        let t = active && (mode == .push ? pushed : Date() < voiceUntil)
        if t != talking { talking = t }
    }

    static let chunk = 160                // 20 ms à 8 kHz
    private let direct = DirectLink()
    private var lastSeq: [String: UInt16] = [:]
    @Published private(set) var directPeers = 0

    private func sendAudio(_ samples: [UInt8]) {
        seq &+= 1
        var packet = Data([0x41])                                // 'A' = audio
        packet.append(contentsOf: Array(myID.utf8))
        packet.append(contentsOf: [UInt8(seq >> 8), UInt8(seq & 0xFF)])
        packet.append(contentsOf: samples)
        guard let sealed = try? AES.GCM.seal(packet, using: key).combined else { return }
        // Envoyé en direct (téléphones proches) ET par internet (membres éloignés) ;
        // le récepteur garde le premier arrivé.
        direct.send(sealed)
        stream.publish(topic, sealed)
    }

    private func sendHello() {
        let n = name.isEmpty ? "Rider" : name
        var packet = Data([0x48])                                // 'H' = présence
        packet.append(contentsOf: Array(myID.utf8))
        packet.append(contentsOf: Array(n.prefix(24).utf8))
        if let sealed = try? AES.GCM.seal(packet, using: key).combined { stream.publish(topic, sealed) }
    }

    // MARK: Réception

    private var names: [String: String] = [:]

    private func received(_ data: Data) {
        guard let box = try? AES.GCM.SealedBox(combined: data), let p = try? AES.GCM.open(box, using: key), p.count > 7 else { return }
        let bytes = [UInt8](p)
        let sender = String(decoding: bytes[1..<7], as: UTF8.self)
        guard sender != myID else { return }
        if bytes[0] == 0x48 {
            let n = String(decoding: bytes[7...], as: UTF8.self)
            names[sender] = n
            members[n] = Date()
            members = members.filter { Date().timeIntervalSince($0.value) < 45 }
            return
        }
        guard bytes[0] == 0x41, bytes.count > 9 else { return }
        // Doublon (reçu en direct puis par internet) ou paquet en retard : ignoré
        let seq = UInt16(bytes[7]) << 8 | UInt16(bytes[8])
        if let last = lastSeq[sender] {
            let diff = Int16(bitPattern: seq &- last)
            if diff <= 0 { return }
        }
        lastSeq[sender] = seq
        directPeers = direct.peerCount
        let samples = bytes[9...]
        guard let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let ch = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        for (i, s) in samples.enumerated() { ch[i] = MuLaw.table[Int(s)] }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
        speaking = names[sender] ?? "Quelqu'un"
        lastSpeakerAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastSpeakerAt) >= 0.5 else { return }
            self.speaking = nil
        }
    }

    /// Bouton guidon (3 appuis) : parler / arrêter de parler.
    func toggleTalk() {
        guard active else { start(); return }
        pushed.toggle()
    }
}

struct IntercomView: View {
    @ObservedObject private var ic = Intercom.shared

    var body: some View {
        List {
            Section {
                TextField("Ton prénom", text: $ic.name)
                TextField("Code du groupe (vide = code du club)", text: $ic.group)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker("Mode", selection: $ic.modeRaw) {
                    ForEach(Intercom.Mode.allCases, id: \.rawValue) { Text(LocalizedStringKey($0.label)).tag($0.rawValue) }
                }
                if ic.mode == .voice {
                    Slider(value: $ic.sensitivity, in: 0...1) { Text("Sensibilité") }
                    ProgressView(value: Double(min(1, ic.level * 12))).tint(ic.talking ? .green : .secondary)
                }
            } footer: {
                Text("Tous ceux qui ont le même code s'entendent, où qu'ils soient. Utilise un casque Bluetooth avec micro (comme ton X1 Plus). En mains libres, le vent peut déclencher la parole : baisse la sensibilité si besoin.")
            }
            Section {
                if ic.code.isEmpty {
                    Text("Entre un code de groupe (ou rejoins un club) pour activer l'intercom.").foregroundStyle(.secondary)
                } else if !ic.active {
                    Button { ic.start() } label: { Label("Activer l'intercom", systemImage: "person.wave.2.fill").bold() }
                } else {
                    LabeledContent("Connexion", value: ic.online ? "en ligne" : "connexion…")
                    LabeledContent("En direct (sans décalage)", value: ic.directPeers > 0 ? "\(ic.directPeers) téléphone(s) proche(s)" : "personne à portée")
                    LabeledContent("Dans le groupe", value: ic.members.isEmpty ? "personne pour l'instant" : ic.members.keys.sorted().joined(separator: ", "))
                    if let s = ic.speaking { Label("\(s) parle…", systemImage: "waveform").foregroundStyle(.green) }
                    if ic.mode == .push {
                        Text(ic.talking ? "🎙️ Tu parles…" : "Maintiens pour parler")
                            .font(.title3.bold())
                            .frame(maxWidth: .infinity, minHeight: 110)
                            .background(RoundedRectangle(cornerRadius: 20).fill(ic.talking ? Color.green.opacity(0.4) : Theme.accent.opacity(0.25)))
                            .gesture(DragGesture(minimumDistance: 0)
                                .onChanged { _ in if !ic.pushed { ic.pushed = true } }
                                .onEnded { _ in ic.pushed = false })
                            .listRowInsets(EdgeInsets())
                    } else if ic.talking {
                        Label("Tu parles…", systemImage: "mic.fill").foregroundStyle(.green)
                    }
                    Button("Couper l'intercom", role: .destructive) { ic.stop() }
                }
            } footer: {
                Text("Bouton guidon : 3 appuis rapides pour parler, 3 appuis pour arrêter.")
            }
        }
        .themedList()
        .navigationTitle("Intercom")
    }
}

// MARK: - Liaison directe entre téléphones proches (Wi-Fi / Bluetooth, sans internet)

/// Quand les membres roulent ensemble (jusqu'à ~50–100 m), la voix passe directement
/// d'iPhone à iPhone : quelques dizaines de millisecondes au lieu de passer par un serveur.
final class DirectLink: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    private static let service = "lynx-ic"
    private let peer = MCPeerID(displayName: String(UUID().uuidString.prefix(8)))
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var channel = ""
    var onData: ((Data) -> Void)?
    var peerCount: Int { session?.connectedPeers.count ?? 0 }

    func start(channel: String) {
        stop()
        self.channel = channel
        let s = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .none)   // déjà chiffré (AES-GCM)
        s.delegate = self
        session = s
        let a = MCNearbyServiceAdvertiser(peer: peer, discoveryInfo: ["c": channel], serviceType: Self.service)
        a.delegate = self
        a.startAdvertisingPeer()
        advertiser = a
        let b = MCNearbyServiceBrowser(peer: peer, serviceType: Self.service)
        b.delegate = self
        b.startBrowsingForPeers()
        browser = b
    }

    func stop() {
        advertiser?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers()
        session?.disconnect()
        advertiser = nil; browser = nil; session = nil
    }

    func send(_ data: Data) {
        guard let s = session, !s.connectedPeers.isEmpty else { return }
        try? s.send(data, toPeers: s.connectedPeers, with: .unreliable)     // pas de renvoi = pas d'attente
    }

    // Seuls les téléphones du même groupe se connectent
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard info?["c"] == channel, let s = session, !s.connectedPeers.contains(peerID),
              peer.displayName < peerID.displayName else { return }       // un seul des deux invite
        browser.invitePeer(peerID, to: s, withContext: Data(channel.utf8), timeout: 10)
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let ok = context.map { String(decoding: $0, as: UTF8.self) == channel } ?? false
        invitationHandler(ok, ok ? session : nil)
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) { onData?(data) }
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {}
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}
