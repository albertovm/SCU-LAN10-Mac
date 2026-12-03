import AppKit
import AVFoundation
import Network
import SwiftUI

struct RemoteFrame {
    let device: UInt16
    let message: UInt16
    let payload: [UInt8]

    static func bytes(_ n: UInt32, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }
    }

    static func number(_ b: ArraySlice<UInt8>) -> UInt32 {
        b.enumerated().reduce(0) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
    }

    func encode(sequence: UInt16) -> Data {
        let raw = Self.bytes(UInt32(device), count: 2) + Self.bytes(UInt32(message), count: 2)
            + Self.bytes(UInt32(payload.count), count: 2) + payload
        let key = Self.bytes(UInt32(sequence), count: 2)
        let body = raw.enumerated().map { $0.element ^ UInt8(truncatingIfNeeded: -$0.offset) ^ key[0] ^ key[1] }
        let header = [0x5a, 0x5a] + Self.bytes(UInt32(raw.count + 4), count: 2) + [0, 1] + key
        return Data(header + body)
    }

    static func decode(_ data: Data) -> Self? {
        let b = Array(data)
        guard (14...16640).contains(b.count), b[0...1].elementsEqual([0x5a, 0x5a]),
              b[4] == 0, b[5] == 1, number(b[2...3]) == b.count - 4 else { return nil }
        let raw = b.dropFirst(8).enumerated().map {
            $0.element ^ UInt8(truncatingIfNeeded: -$0.offset) ^ b[6] ^ b[7]
        }
        guard number(raw[4...5]) == raw.count - 6 else { return nil }
        return Self(device: UInt16(number(raw[0...1])), message: UInt16(number(raw[2...3])),
                    payload: Array(raw.dropFirst(6)))
    }

    static func login(user: String, password: String) -> Self? {
        func field(_ value: String) -> [UInt8]? {
            let b = Array(value.utf8)
            guard b.count <= 31, b.allSatisfy({ (32...126).contains($0) }) else { return nil }
            return b + Array(repeating: 0, count: 33 - b.count)
        }
        guard !user.isEmpty, let userField = field(user), let passField = field(password) else { return nil }
        return Self(device: 0, message: 0x0101, payload: [1, 0] + userField + passField)
    }
}

private struct QuickMemoryEntry: Codable, Identifiable {
    var id = UUID()
    var frequency: UInt64
    var mode: String
}

struct RadioMemoryChannel: Identifiable {
    let channel: Int
    let frequency: UInt32
    let mode: Int
    let tag: String
    var id: Int { channel }
}

final class RemoteSessionCredentials: ObservableObject {
    static let shared = RemoteSessionCredentials()
    @Published var host = "192.168.2.10"
    @Published var user = "admin"
    @Published var password = ""
    private init() {}
}

private final class RadioAudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var scheduledFrames = 0
    private var generation = 0
    private var channelVolumes: [Int: Double] = [0: 0.5, 1: 0.5]

    init() { engine.attach(player) }

    func play(_ samples: [UInt8], codec: UInt8, rate: Double, channels: Int, buffer: Int) throws {
        guard let stream = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) else { return }
        if format != stream || !engine.isRunning {
            stop()
            engine.connect(player, to: engine.mainMixerNode, format: stream)
            try engine.start()
            format = stream
        }
        let byteWidth = codec == 3 ? 1 : 2
        let n = samples.count / (byteWidth * channels)
        guard n > 0, scheduledFrames < Int(rate * Double(max(120, buffer * 2)) / 1000),
              let pcm = AVAudioPCMBuffer(pcmFormat: stream, frameCapacity: AVAudioFrameCount(n)),
              let output = pcm.floatChannelData else { return }
        pcm.frameLength = AVAudioFrameCount(n)
        for index in 0..<n {
            for channel in 0..<channels {
                let offset = (index * channels + channel) * byteWidth
                let amplitude: Int
                if codec == 3 {
                    let code = Int(~samples[offset])
                    let magnitude = (((code & 15) << 3) + 132) << ((code >> 4) & 7)
                    amplitude = (code & 128 == 0) ? magnitude - 132 : 132 - magnitude
                } else {
                    amplitude = Int(Int16(bitPattern: UInt16(samples[offset]) | UInt16(samples[offset + 1]) << 8))
                }
                output[channel][index] = Float(amplitude) / 32768 * Float(channelVolumes[channel] ?? 1)
            }
        }
        scheduledFrames += n
        let generation = self.generation
        player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.scheduledFrames = max(0, self.scheduledFrames - n)
            }
        }
        if !player.isPlaying && scheduledFrames >= Int(rate * Double(min(200, buffer)) / 1000) { player.play() }
    }

    func setVolume(_ value: Double) { player.volume = Float(value) }
    func setChannelVolume(_ value: Double, channel: Int) {
        guard (0...1).contains(channel) else { return }
        channelVolumes[channel] = min(1, max(0, value))
    }

    func stop() {
        generation &+= 1
        player.stop()
        engine.stop()
        engine.disconnectNodeOutput(player)
        format = nil
        scheduledFrames = 0
    }
}

final class RemoteConnection: ObservableObject {
    @Published private(set) var status = "Informe a conta de controle remoto do SCU-LAN10."
    @Published private(set) var busy = false
    @Published private(set) var authenticated = false
    @Published private(set) var vfoA: UInt64?
    @Published private(set) var vfoB: UInt64?
    @Published private(set) var mainUsesVFOA = true
    @Published private(set) var live = false
    @Published private(set) var modesByReceiver: [Int: String] = [:]
    @Published private(set) var receiveFlags: [String: Bool] = [:]
    @Published private(set) var rfGains: [Int: Int] = [:]
    @Published private(set) var filterShifts: [Int: Int] = [:]
    @Published private(set) var filterWidths: [Int: Int] = [:]
    @Published private(set) var vctEnabled: [Int: Bool] = [:]
    @Published private(set) var vctValues: [Int: Int] = [:]
    @Published private(set) var clarifierRX: [Int: Bool] = [:]
    @Published private(set) var clarifierTX: [Int: Bool] = [:]
    @Published private(set) var clarifierOffsets: [Int: Int] = [:]
    @Published private(set) var receiveOptions: [String: Int] = [:]
    @Published private(set) var rfFilters: [Int: Int] = [:]
    @Published private(set) var filterStates: [Int: Bool] = [:]
    @Published private(set) var toolStates: [String: Int] = [:]
    @Published private(set) var functionSettings: [String: Int] = [:]
    @Published private(set) var functionTone: [Int: Int] = [:]
    @Published private(set) var memoryChannels: [RadioMemoryChannel] = []
    @Published private(set) var memoryStatus = "Memória ainda não lida"
    @Published private(set) var memoryGroupByReceiver: [Int: Int] = [0: 0, 1: 0]
    @Published private(set) var activeMemoryChannel: [Int: Int] = [:]
    @Published private(set) var transmitting = false
    @Published private(set) var radioPowerOn: Bool?
    @Published private(set) var meterValues: [[String: Int]] = [[:], [:]]
    @Published private(set) var micGain: Int?
    @Published private(set) var mainSpectrum: [[UInt8]] = []
    @Published private(set) var subSpectrum: [[UInt8]] = []
    @Published private(set) var mainScopeCount = 0
    @Published private(set) var subScopeCount = 0
    @Published private(set) var scopeStatus = "Espectro desconectado"
    @Published private(set) var scopeSettings: [Int: Int] = [:]
    @Published private(set) var scopeStarts: [Int: Int] = [:]
    @Published private(set) var scopeLevel: [Int: Double] = [:]
    @Published private(set) var audioScope: [Int: [UInt8]] = [:]
    @Published private(set) var audioStatus = "Áudio desconectado"
    @Published var audioVolume = 0.65 { didSet { audioPlayer.setVolume(audioMuted ? 0 : audioVolume) } }
    @Published var audioMuted = false { didSet { audioPlayer.setVolume(audioMuted ? 0 : audioVolume) } }
    @Published var receiverAudioVolumes: [Int: Int] = [0: 50, 1: 50] {
        didSet { for rx in 0...1 { applyReceiverAudioVolume(rx) } }
    }
    @Published var receiverAudioMuted: [Int: Bool] = [0: false, 1: false] {
        didSet { for rx in 0...1 { applyReceiverAudioVolume(rx) } }
    }
    static let scopeSpans = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000]
    var mainFrequency: UInt64? { mainUsesVFOA ? vfoA : vfoB }
    var subFrequency: UInt64? { mainUsesVFOA ? vfoB : vfoA }
    private var polling: Timer?
    private var meterPolling: Timer?
    private var lastCAT = Date.distantPast
    private var catSequence: UInt16 = 0
    private var heartbeat = 0
    private var channel: NWConnection?
    private var cat: NWConnection?
    private var scope: NWConnection?
    private var audio: NWConnection?
    private var audioEndpoint: NWEndpoint.Port?
    private let audioPlayer = RadioAudioPlayer()
    private var audioRate: UInt32 = 16000
    private var audioCodec: UInt8 = 1
    private var audioBuffer = 100
    private var audioSendBuffer = 200
    private var audioSequence: UInt16?
    private var scopeEndpoint: NWEndpoint.Port?
    private var lastScopePublish = Date.distantPast
    private var bufferedMainScope: [[UInt8]] = []
    private var bufferedSubScope: [[UInt8]] = []
    private var catEndpoint: NWEndpoint.Port?
    private var baud: UInt32 = 38400
    private var text = ""
    private var memoryReadRequested = false
    private var powerTransition = false
    private var session: UInt32?
    private var sequence: UInt32 = 0

    func connect(host: String, port: String, user: String, password: String,
                 catPort: String? = nil, model: String = "FTDX10", scopePort: String? = nil,
                 audioPort: String? = nil, audioQuality: String = "PCM (16 kHz)",
                 receiveBuffer: Int = 100, sendBuffer: Int = 200) {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let portNumber = UInt16(port), portNumber > 0, let endpoint = NWEndpoint.Port(rawValue: portNumber),
              let login = RemoteFrame.login(user: user, password: password) else {
            status = "Confira o endereço, a porta e as credenciais ASCII de até 31 caracteres."
            return
        }
        catEndpoint = catPort.flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:))
        if catPort != nil && catEndpoint == nil { status = "Confira a porta CAT."; return }
        scopeEndpoint = scopePort.flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:))
        if scopePort != nil && scopeEndpoint == nil { status = "Confira a porta de espectro."; return }
        audioEndpoint = audioPort.flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:))
        if audioPort != nil && audioEndpoint == nil { status = "Confira a porta de áudio."; return }
        audioRate = audioQuality.contains("16") ? 16000 : 8000
        audioCodec = audioQuality.hasPrefix("µ") ? 3 : 1
        audioBuffer = min(1000, max(100, receiveBuffer))
        audioSendBuffer = min(1000, max(100, sendBuffer))
        audioSequence = nil
        audioPlayer.setVolume(audioMuted ? 0 : audioVolume)
        mainSpectrum.removeAll()
        subSpectrum.removeAll()
        mainScopeCount = 0
        subScopeCount = 0
        bufferedMainScope.removeAll()
        bufferedSubScope.removeAll()
        scopeStatus = "Espectro desconectado"
        scopeSettings.removeAll()
        scopeStarts.removeAll()
        scopeLevel.removeAll()
        audioScope.removeAll()
        lastScopePublish = .distantPast
        baud = model == "FT-710" ? 115200 : 38400
        vfoA = nil
        vfoB = nil
        mainUsesVFOA = true
        modesByReceiver = [:]
        receiveFlags = [:]
        rfGains = [:]
        filterShifts = [:]
        filterWidths = [:]
        vctEnabled = [:]
        vctValues = [:]
        clarifierRX = [:]
        clarifierTX = [:]
        clarifierOffsets = [:]
        receiveOptions = [:]
        rfFilters = [:]
        filterStates = [:]
        toolStates = [:]
        transmitting = false
        radioPowerOn = nil
        micGain = nil
        catSequence = 0
        text = ""
        memoryChannels = []
        memoryStatus = "Solicitando memória ao rádio…"
        memoryGroupByReceiver = [0: 0, 1: 0]
        activeMemoryChannel = [:]
        memoryReadRequested = false
        busy = true
        status = "Conectando à porta UDP \(portNumber)…"
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpoint, using: .udp)
        channel = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.channel === connection else { return }
            switch state {
            case .ready:
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, self.channel === connection else { return }
                    if case .failed(let error) = state { self.finish(error.localizedDescription) }
                }
                self.status = "Aguardando resposta do login remoto…"
                self.send(RemoteFrame(device: 0, message: 0x0107, payload: [0, 0, 0, 0]), on: connection)
                self.send(login, on: connection)
                self.receive(connection)
            case .failed(let error): self.finish(error.localizedDescription)
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak connection] in
            guard let self, let connection, self.channel === connection, !self.authenticated else { return }
            self.finish("O equipamento não respondeu ao login remoto.")
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.channel === connection else { return }
            if let error { self.finish(error.localizedDescription); return }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 0, frame.message == 0x0181,
               frame.payload.count == 14, self.session == nil {
                let result = RemoteFrame.number(frame.payload[4...7])
                guard result == 0 else { self.finish("Login remoto recusado (código \(result))."); return }
                self.session = RemoteFrame.number(frame.payload[0...3])
                self.authenticated = true
                if let port = self.catEndpoint, let sid = self.session {
                    self.status = "Login aceito. Solicitando abertura do CAT…"
                    let payload = RemoteFrame.bytes(sid, count: 4)
                        + RemoteFrame.bytes(UInt32(port.rawValue), count: 2) + RemoteFrame.bytes(self.baud, count: 4)
                    self.send(RemoteFrame(device: 1, message: 0x0103, payload: payload), on: connection)
                    self.catTimeout(connection)
                    self.receive(connection)
                    return
                }
                self.status = "Login remoto aceito. Encerrando sessão de teste…"
                self.disconnect(result: "Login remoto validado. Sessão de teste encerrada.")
                return
            }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 1, frame.message == 0x0183,
               frame.payload.count == 4, let sid = self.session, let port = self.catEndpoint, self.cat == nil {
                let result = RemoteFrame.number(frame.payload[0...3])
                guard result == 0 else { self.disconnect(result: "Abertura do CAT recusada (código \(result))."); return }
                self.openCAT(control: connection, port: port, sid: sid)
            }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 6, frame.message == 0x0183,
               frame.payload.count == 4, let sid = self.session, let port = self.scopeEndpoint, self.scope == nil {
                let result = RemoteFrame.number(frame.payload[0...3])
                if result == 0 { self.openScope(control: connection, port: port, sid: sid) }
                else { self.scopeStatus = "Abertura do espectro recusada (\(result))" }
            }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 2, frame.message == 0x0183,
               frame.payload.count == 4, let sid = self.session, let port = self.audioEndpoint, self.audio == nil {
                let result = RemoteFrame.number(frame.payload[0...3])
                if result == 0 { self.openAudio(control: connection, port: port, sid: sid) }
                else { self.audioStatus = "Abertura de áudio recusada (\(result))" }
            }
            self.receive(connection)
        }
    }

    private func openCAT(control: NWConnection, port: NWEndpoint.Port, sid: UInt32) {
        guard case .hostPort(let host, _) = control.endpoint else {
            disconnect(result: "Endereço CAT inválido.")
            return
        }
        status = "Canal CAT aberto. Conectando à porta UDP \(port.rawValue)…"
        let path = NWConnection(host: host, port: port, using: .udp)
        cat = path
        path.stateUpdateHandler = { [weak self, weak path] state in
            guard let self, let path, self.cat === path else { return }
            switch state {
            case .ready:
                self.send(RemoteFrame(device: 1, message: 0x0104, payload: RemoteFrame.bytes(sid, count: 4)), on: path)
                self.receiveCAT(path, sid: sid)
            case .failed(let error): self.disconnect(result: "CAT: \(error.localizedDescription)")
            default: break
            }
        }
        path.start(queue: .main)
    }

    private func receiveCAT(_ path: NWConnection, sid: UInt32) {
        path.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.cat === path else { return }
            if let error { self.disconnect(result: error.localizedDescription); return }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 1 {
                if frame.message == 0x0184, frame.payload.count == 4, !self.live {
                    let result = RemoteFrame.number(frame.payload[0...3])
                    guard result == 0 else { self.disconnect(result: "Conexão CAT recusada (código \(result))."); return }
                    self.live = true
                    self.status = "Sessão CAT ativa. Aguardando dados do FTDX10…"
                    self.startPolling()
                    self.requestMemoryChannels()
                    self.requestScope(sid: sid)
                    self.requestAudio(sid: sid)
                } else if frame.message == 0x0185, frame.payload.count > 4 {
                    self.consumeCAT(frame.payload.dropFirst(4))
                }
            }
            self.receiveCAT(path, sid: sid)
        }
    }

    private func requestAudio(sid: UInt32) {
        guard let channel, let port = audioEndpoint else { return }
        audioStatus = "Abrindo canal de áudio…"
        let payload = RemoteFrame.bytes(sid, count: 4) + RemoteFrame.bytes(UInt32(port.rawValue), count: 2)
        send(RemoteFrame(device: 2, message: 0x0103, payload: payload), on: channel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self, weak channel] in
            guard let self, let channel, self.channel === channel, self.session == sid,
                  self.audioStatus.hasSuffix("…") else { return }
            self.audioStatus = "Sem pacotes de áudio de recepção."
        }
    }

    private func openAudio(control: NWConnection, port: NWEndpoint.Port, sid: UInt32) {
        guard case .hostPort(let host, _) = control.endpoint else { return }
        let path = NWConnection(host: host, port: port, using: .udp)
        audio = path
        path.stateUpdateHandler = { [weak self, weak path] state in
            guard let self, let path, self.audio === path else { return }
            switch state {
            case .ready:
                self.send(RemoteFrame(device: 2, message: 0x0104, payload: RemoteFrame.bytes(sid, count: 4)), on: path)
                self.receiveAudio(path, sid: sid)
            case .failed(let error): self.audioStatus = "Áudio: \(error.localizedDescription)"
            default: break
            }
        }
        path.start(queue: .main)
    }

    private func receiveAudio(_ path: NWConnection, sid: UInt32) {
        path.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.audio === path else { return }
            if let error { self.audioStatus = "Áudio: \(error.localizedDescription)"; return }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 2 {
                if frame.message == 0x0184, frame.payload.count == 4 {
                    let result = RemoteFrame.number(frame.payload[0...3])
                    if result == 0 {
                        self.audioStatus = "Aguardando pacotes de recepção…"
                        // Startup format descriptor, with zero microphone samples.
                        let payload = RemoteFrame.bytes(sid, count: 4) + [0, 0, self.audioCodec, 2]
                            + RemoteFrame.bytes(self.audioRate, count: 4) + [1, 0, 0, 0, 0, 0, 0, 0]
                            + RemoteFrame.bytes(UInt32(self.audioBuffer), count: 2)
                            + RemoteFrame.bytes(UInt32(self.audioSendBuffer), count: 2) + [100, 100, 0, 0]
                        self.send(RemoteFrame(device: 2, message: 0x0105, payload: payload), on: path)
                    } else { self.audioStatus = "Conexão de áudio recusada (\(result))" }
                } else if frame.message == 0x0185 {
                    self.playAudio(frame.payload)
                }
            }
            self.receiveAudio(path, sid: sid)
        }
    }

    private func playAudio(_ payload: [UInt8]) {
        guard payload.count >= 24 else { return }
        let length = Int(RemoteFrame.number(payload[22...23]))
        let codec = payload[2]
        let channels = Int(payload[3])
        let rate = RemoteFrame.number(payload[4...7])
        let sequence = UInt16(RemoteFrame.number(payload[0...1]))
        guard (1...1280).contains(length), payload.count >= 24 + length, [1, 3].contains(codec),
              (1...2).contains(channels), [8000, 16000].contains(rate) else { return }
        if let previous = audioSequence {
            let delta = Int16(bitPattern: sequence &- previous)
            guard delta > 0 else { return }
        }
        audioSequence = sequence
        do {
            try audioPlayer.play(Array(payload[24..<24 + length]), codec: codec, rate: Double(rate),
                                 channels: channels, buffer: audioBuffer)
            let label = "Recebendo áudio • \(rate / 1000) kHz • \(channels == 1 ? "mono" : "estéreo")"
            if audioStatus != label { audioStatus = label }
        } catch {
            audioStatus = "Saída de áudio: \(error.localizedDescription)"
        }
    }

    private func requestScope(sid: UInt32) {
        guard let channel, let port = scopeEndpoint else { return }
        scopeStatus = "Abrindo canal de espectro…"
        let payload = RemoteFrame.bytes(sid, count: 4) + RemoteFrame.bytes(UInt32(port.rawValue), count: 2)
        send(RemoteFrame(device: 6, message: 0x0103, payload: payload), on: channel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak channel] in
            guard let self, let channel, self.channel === channel, self.session == sid,
                  self.mainSpectrum.isEmpty, self.scopeStatus.hasSuffix("…") else { return }
            self.scopeStatus = "Sem amostras de espectro"
        }
    }

    private func openScope(control: NWConnection, port: NWEndpoint.Port, sid: UInt32) {
        guard case .hostPort(let host, _) = control.endpoint else { return }
        let path = NWConnection(host: host, port: port, using: .udp)
        scope = path
        path.stateUpdateHandler = { [weak self, weak path] state in
            guard let self, let path, self.scope === path else { return }
            switch state {
            case .ready:
                self.scopeStatus = "Conectando ao fluxo de espectro…"
                self.send(RemoteFrame(device: 6, message: 0x0104, payload: RemoteFrame.bytes(sid, count: 4)), on: path)
                self.receiveScope(path)
            case .failed(let error): self.scopeStatus = "Espectro: \(error.localizedDescription)"
            default: break
            }
        }
        path.start(queue: .main)
    }

    private func receiveScope(_ path: NWConnection) {
        path.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.scope === path else { return }
            if let error { self.scopeStatus = "Espectro: \(error.localizedDescription)"; return }
            if let data, let frame = RemoteFrame.decode(data), frame.device == 6 {
                if frame.message == 0x0184, frame.payload.count == 4 {
                    let code = RemoteFrame.number(frame.payload[0...3])
                    self.scopeStatus = code == 0 ? "Aguardando amostras de espectro…" : "Conexão de espectro recusada (\(code))"
                } else if frame.message == 0x0185, (1670...4096).contains(frame.payload.count) {
                    self.storeScope(frame.payload)
                }
            }
            self.receiveScope(path)
        }
    }

    private func storeScope(_ bytes: [UInt8]) {
        // SaveStore reads 791 bins at each offset. Its short-span branch
        // reads the central 391 starting 200 bytes into the primary block.
        let shortSpan = bytes.count > 2916 && bytes[2916] == 2
        let mainBins: Range<Int> = shortSpan ? 229..<620 : 29..<820
        if scopeSettings[8] != 1 { bufferedMainScope.append(bytes[mainBins].map { 255 - $0 }) }
        if !shortSpan && scopeSettings[18] != 1 {
            bufferedSubScope.append(bytes[879..<1670].map { 255 - $0 })
        }
        let now = Date()
        guard now.timeIntervalSince(lastScopePublish) >= 0.075 else { return }
        lastScopePublish = now
        if let last = bufferedMainScope.last, let before = mainSpectrum.last, before.count != last.count {
            mainSpectrum.removeAll()
            mainScopeCount = 0
        }
        if !bufferedMainScope.isEmpty {
            mainScopeCount += bufferedMainScope.count
            mainSpectrum = Array((mainSpectrum + bufferedMainScope).suffix(600))
            bufferedMainScope.removeAll(keepingCapacity: true)
        }
        if shortSpan && !subSpectrum.isEmpty { clearScope(1) }
        if !bufferedSubScope.isEmpty {
            subScopeCount += bufferedSubScope.count
            subSpectrum = Array((subSpectrum + bufferedSubScope).suffix(600))
            bufferedSubScope.removeAll(keepingCapacity: true)
        }
        if bytes.count >= 2900 {
            audioScope = [0: Array(bytes[1700..<2300]), 1: Array(bytes[2300..<2900])]
        }
        if scopeStatus != "Espectro ao vivo" { scopeStatus = "Espectro ao vivo" }
    }

    private func consumeCAT(_ bytes: ArraySlice<UInt8>) {
        let binary = Array(bytes)
        if binary.count == 15, binary.starts(with: [0x53, 0x50, 0x4D]),
           UInt8(truncatingIfNeeded: binary.dropLast().reduce(0) { $0 + Int($1) }) == binary.last {
            let fields = ["S_MAIN", "S_SUB", "PO", "SWR", "COMP", "ALC", "VDD", "ID", "TEMP"]
            var main = meterValues[0]
            var sub = meterValues[1]
            for (index, field) in fields.enumerated() {
                let value = Int(binary[index + 3])
                main[field] = value
                sub[field] = value
            }
            meterValues = [main, sub]
            return
        }
        if binary.count == 10_572, binary[0] == 0x45, binary[1] == 0x38 {
            decodeMemoryChannels(Array(binary.dropFirst(2)))
            return
        }
        text += String(decoding: bytes, as: UTF8.self)
        while let end = text.firstIndex(of: ";") {
            let line = text[..<end]
            if let hz = UInt64(line.dropFirst(2)), hz > 0 {
                if line.hasPrefix("FA") {
                    let rx = mainUsesVFOA ? 0 : 1
                    if vfoA != hz && scopeMode(rx) != 2 { clearScope(rx) }
                    vfoA = hz
                    lastCAT = Date()
                }
                if line.hasPrefix("FB") {
                    let rx = mainUsesVFOA ? 1 : 0
                    if vfoB != hz && scopeMode(rx) != 2 { clearScope(rx) }
                    vfoB = hz
                    lastCAT = Date()
                }
            }
            if line.hasPrefix("VS"), line.count == 3,
               let selection = line.last?.wholeNumberValue, (0...1).contains(selection) {
                mainUsesVFOA = selection == 0
            }
            if line.hasPrefix("MD"), line.count == 4,
               let rx = line[line.index(line.startIndex, offsetBy: 2)].wholeNumberValue,
               (0...1).contains(rx) { modesByReceiver[rx] = String(line.suffix(1)) }
            if line.hasPrefix("TX"), line.count == 3, let value = Int(line.suffix(1)) {
                transmitting = value == 1 || value == 2
            }
            if line.hasPrefix("PS"), let value = Int(line.dropFirst(2)), (0...1).contains(value) {
                radioPowerOn = value == 1
            }
            if line.hasPrefix("IS"), line.count == 9 {
                let chars = Array(line)
                if let rx = chars[2].wholeNumberValue, let amount = Int(String(chars[5...8])), (0...1).contains(rx) {
                    filterShifts[rx] = chars[4] == "-" ? -amount : amount
                }
            }
            if line.hasPrefix("SH"), line.count == 6 {
                let chars = Array(line)
                if let rx = chars[2].wholeNumberValue, let width = Int(String(chars[4...5])), (0...1).contains(rx) {
                    filterWidths[rx] = width
                }
            }
            if line.hasPrefix("VT"), line.count == 8, let raw = Int(line.dropFirst(2)) {
                let rx = raw / 100_000
                if (0...1).contains(rx) {
                    vctEnabled[rx] = (raw / 10_000) % 10 == 1
                    vctValues[rx] = (raw / 10) % 1_000
                }
            }
            if line.hasPrefix("CF"), line.count == 10 {
                let chars = Array(line)
                if let rx = chars[2].wholeNumberValue, (0...1).contains(rx) {
                    if chars[4] == "0", let rxOn = chars[5].wholeNumberValue, let txOn = chars[6].wholeNumberValue {
                        clarifierRX[rx] = rxOn > 0
                        clarifierTX[rx] = txOn > 0
                    } else if chars[4] == "1", let magnitude = Int(String(chars[6...9])) {
                        clarifierOffsets[rx] = chars[5] == "-" ? -magnitude : magnitude
                    }
                }
            }
            for (command, key) in [("VX", "VOX"), ("SY", "SYNC"), ("ST", "SPLIT")] where line.hasPrefix(command) {
                if let state = Int(line.dropFirst(command.count)), (0...9).contains(state) { toolStates[key] = state }
            }
            for (command, key) in [("PC", "RF POWER"), ("ML0", "MONI LEVEL"),
                                   ("VG", "VOX GAIN"), ("VD", "VOX DELAY"), ("AV", "ANTI VOX"),
                                   ("NL0", "NB LEVEL")] where line.hasPrefix(command) {
                if let value = Int(line.dropFirst(command.count)), value >= 0 { functionSettings[key] = value }
            }
            if line.hasPrefix("RL"), line.count == 5,
               let channel = Int(line.dropFirst(2).prefix(1)), let value = Int(line.suffix(2)), channel == 0 {
                functionSettings["DNR LEVEL"] = value
            }
            if line.hasPrefix("OS"), line.count == 4, let raw = Int(line.suffix(2)),
               (0...1).contains(raw / 10), (0...2).contains(raw % 10) {
                functionSettings["RPT"] = raw % 10
            }
            if line.hasPrefix("CT"), line.count == 4, let raw = Int(line.suffix(2)),
               (0...1).contains(raw / 10), (0...2).contains(raw % 10) {
                functionSettings["ENC/DEC"] = raw % 10
            }
            if line.hasPrefix("CN"), line.count == 7, let raw = Int(line.dropFirst(2)),
               (0...1).contains(raw / 10_000), (0...1).contains((raw / 1_000) % 10),
               (0..<50).contains(raw % 1_000) {
                functionTone[raw / 10_000] = raw % 1_000
                if raw / 10_000 == 0 { functionSettings["TONE FREQ"] = raw % 1_000 }
            }
            if line.hasPrefix("AS"), line.count == 6, let raw = Int(line.dropFirst(2)),
               (0...9).contains(raw / 1_000), (0...100).contains(raw % 1_000), raw / 1_000 == 1 {
                functionSettings["MIC EQ"] = raw % 1_000
            }
            if line.hasPrefix("AC"), let value = Int(line.dropFirst(2)), value >= 0 { toolStates["TUNE"] = value % 10 }
            if line.hasPrefix("ML"), line.count == 6, let raw = Int(line.dropFirst(2)), raw / 1000 == 0 { toolStates["MONI"] = raw % 1000 }
            if line.hasPrefix("PR0"), line.count == 4, let state = Int(line.suffix(1)) { toolStates["MIC PROC"] = state }
            if line.hasPrefix("MG"), line.count == 5, let value = Int(line.suffix(3)), (0...100).contains(value) { micGain = value }
            if line.hasPrefix("KP"), line.count == 4, let value = Int(line.suffix(2)) { toolStates["CW PITCH"] = value }
            if line.hasPrefix("KS"), line.count == 5, let value = Int(line.suffix(3)), (4...60).contains(value) { toolStates["CW SPEED"] = value }
            if line.hasPrefix("RG"), line.count == 6,
               let rx = line[line.index(line.startIndex, offsetBy: 2)].wholeNumberValue,
               let gain = Int(line.dropFirst(3)), (0...1).contains(rx), (0...255).contains(gain) { rfGains[rx] = gain }
            for command in ["NB", "NR", "BC"] where line.hasPrefix(command) && line.count == 4 {
                let chars = Array(line)
                if let rx = chars[2].wholeNumberValue, (0...1).contains(rx) {
                    receiveFlags[command + String(rx)] = chars[3] != "0"
                }
            }
            for command in ["AN", "RA", "PA", "GT"] where line.hasPrefix(command) {
                let chars = Array(line)
                let expectedCount = command == "AN" ? 5 : 4
                if chars.count == expectedCount, let rx = chars[2].wholeNumberValue,
                   let value = chars[3].wholeNumberValue, (0...1).contains(rx) {
                    receiveOptions[command + String(rx)] = value
                }
            }
            if line.hasPrefix("RF"), line.count == 4 {
                let chars = Array(line)
                if let rx = chars[2].wholeNumberValue,
                   let raw = Int(String(chars[3]), radix: 16), (0...1).contains(rx), (6...10).contains(raw) {
                    // The CAT reply maps RF06...RF0A to UI filters 5...1.
                    rfFilters[rx] = 11 - raw
                }
            }
            if line.hasPrefix("CO"), line.count == 8, let raw = Int(line.dropFirst(2)) {
                let rx = raw / 100_000
                let type = (raw / 10_000) % 10
                if (0...1).contains(rx), [0, 2].contains(type) {
                    filterStates[rx * 10 + type] = raw % 10_000 != 0
                }
            }
            if line.hasPrefix("BP"), line.count == 7, let raw = Int(line.dropFirst(2)) {
                let rx = raw / 10_000
                if (0...1).contains(rx) { filterStates[rx * 10 + 1] = raw % 10_000 != 0 }
            }
            let fields = Array(line)
            if line.hasPrefix("SS"), fields.count >= 5,
               let rx = fields[2].wholeNumberValue, (0...1).contains(rx),
               let type = fields[3].wholeNumberValue, [5, 6, 8].contains(type),
               let value = Int(String(fields[4]), radix: type == 6 ? 16 : 10) {
                let key = rx * 10 + type
                if scopeSettings[key] != value && type != 8 { clearScope(rx) }
                scopeSettings[key] = value
            }
            if line.hasPrefix("SS"), fields.count == 9, fields[3] == "4",
               let rx = fields[2].wholeNumberValue, (0...1).contains(rx),
               let level = Double(String(fields[4...])), (-30...30).contains(level) {
                scopeLevel[rx] = level
            }
            if line.hasPrefix("FD"), fields.count == 14,
               let rx = fields[2].wholeNumberValue, (0...1).contains(rx),
               let type = fields[4].wholeNumberValue, [1, 2].contains(type),
               let start = Int(String(fields[5...])), start > 0 {
                let key = rx * 10 + type
                if scopeStarts[key] != start && scopeMode(rx) == type { clearScope(rx) }
                scopeStarts[key] = start
            }
            if line == "?" { status = "O rádio recusou um comando CAT." }
            text.removeSubrange(...end)
        }
        if vfoA != nil && status.hasPrefix("Sessão CAT ativa") { status = "Conectado ao rádio." }
        if text.utf8.count > 256 { text.removeAll() }
    }

    private func requestMemoryChannels() {
        guard live, !memoryReadRequested else { return }
        memoryReadRequested = true
        memoryStatus = "Lendo os canais de memória do rádio…"
        sendCAT("E8;")
    }

    private func decodeMemoryChannels(_ payload: [UInt8]) {
        guard payload.count == 10_570 else {
            memoryStatus = "Resposta de memória incompleta (\(payload.count) bytes)."
            return
        }
        let seed = payload[0]
        let decoded = payload.enumerated().map { index, byte in index == 0 ? byte : byte &- seed }
        let equipment = UInt16(decoded[0]) << 8 | UInt16(decoded[1])
        guard equipment == 0x0086 else {
            memoryStatus = String(format: "Resposta de memória de outro equipamento (ID %04X).", equipment)
            return
        }
        let checksum = decoded[10_568]
        let calculated = decoded[5...10_568].reduce(UInt8(0)) { $0 &+ $1 }
        guard checksum == calculated else {
            memoryStatus = "Checksum da memória inválido."
            return
        }
        let modeCAT: [Int: Int] = [0: 1, 1: 2, 2: 3, 3: 4, 4: 5, 5: 6,
                                   6: 7, 7: 8, 8: 9, 9: 10, 10: 11, 11: 12]
        var channels: [RadioMemoryChannel] = []
        for index in 0..<99 {
            let use = decoded[6 + index / 8] & (1 << (index % 8)) != 0
            let clear = decoded[0x16 + index / 8] & (1 << (index % 8)) != 0
            guard use && clear else { continue } // MemChDataStatus.VALID = 3 in the original.
            let base = 0x26 + index * 0x5A
            guard let catMode = modeCAT[Int(decoded[base] & 0x0F)] else { continue }
            let frequency = decoded[(base + 74)..<(base + 78)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard (30_000...75_000_000).contains(frequency) else { continue }
            let tagBytes = decoded[(base + 78)..<(base + 90)]
            let tag = String(bytes: tagBytes.prefix { $0 != 0 }, encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            channels.append(RadioMemoryChannel(channel: index, frequency: frequency, mode: catMode, tag: tag))
        }
        memoryChannels = channels
        memoryStatus = "\(channels.count) canais válidos • checksum confirmado"
    }

    func setMemoryGroup(_ group: Int, rx: Int) {
        guard (0...1).contains(rx), (0...5).contains(group) else { return }
        memoryGroupByReceiver[rx] = group
    }

    func cycleMemoryGroup(rx: Int) {
        let current = memoryGroupByReceiver[rx] ?? 0
        setMemoryGroup((current + 1) % 6, rx: rx)
    }

    func channelsForMemoryGroup(rx: Int) -> [RadioMemoryChannel] {
        let group = memoryGroupByReceiver[rx] ?? 0
        let ranges: [Range<Int>] = [0..<19, 19..<39, 39..<59, 59..<79, 79..<99]
        guard group > 0 else { return memoryChannels }
        return memoryChannels.filter { ranges[group - 1].contains($0.channel) }
    }

    func advanceMemoryChannel(rx: Int, direction: Int = 1) {
        let channels = channelsForMemoryGroup(rx: rx).sorted { $0.channel < $1.channel }
        guard !channels.isEmpty else { return }
        let current = activeMemoryChannel[rx].flatMap { value in channels.firstIndex { $0.channel == value } }
        let delta = direction < 0 ? -1 : 1
        let next = ((current ?? (delta > 0 ? -1 : 0)) + delta + channels.count) % channels.count
        selectMemoryChannel(channels[next], rx: rx)
    }

    func selectMemoryChannel(_ channel: RadioMemoryChannel, rx: Int) {
        guard live, (0...1).contains(rx), memoryChannels.contains(where: { $0.channel == channel.channel }) else { return }
        activeMemoryChannel[rx] = channel.channel
        let useVFOA = rx == 0 ? mainUsesVFOA : !mainUsesVFOA
        let field = useVFOA ? "FA" : "FB"
        let digits = String(channel.frequency)
        let mode = String(channel.mode, radix: 16, uppercase: true)
        sendCAT(field + String(repeating: "0", count: max(0, 9 - digits.count)) + digits
                + ";\(field);MD\(rx)\(mode);MD\(rx);")
    }

    private func catTimeout(_ control: NWConnection) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak control] in
            guard let self, let control, self.channel === control, self.session != nil, !self.live else { return }
            self.disconnect(result: "Leitura incompleta. Última etapa: \(self.status)")
        }
    }

    private func startPolling() {
        lastCAT = Date()
        heartbeat = 0
        poll()
        polling?.invalidate()
        polling = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        meterPolling?.invalidate()
        meterPolling = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.pollMeter() }
    }

    private func pollMeter() {
        guard live, !powerTransition else { return }
        let command = Array("SPMT2".utf8)
        let checksum = UInt8(truncatingIfNeeded: command.reduce(0) { $0 + Int($1) })
        sendCAT(command + [checksum, 0x3B])
    }

    private func poll() {
        guard let channel, let cat, let session, live, !powerTransition else { return }
        if Date().timeIntervalSince(lastCAT) > 9 {
            disconnect(result: "O rádio deixou de responder às consultas de frequência.")
            return
        }
        if heartbeat.isMultiple(of: 2) {
            let payload = RemoteFrame.bytes(session, count: 4)
            send(RemoteFrame(device: 0, message: 0x0107, payload: payload), on: channel)
            send(RemoteFrame(device: 1, message: 0x0107, payload: payload), on: cat)
            if let scope { send(RemoteFrame(device: 6, message: 0x0107, payload: payload), on: scope) }
            if let audio { send(RemoteFrame(device: 2, message: 0x0107, payload: payload), on: audio) }
        }
        heartbeat = (heartbeat + 1) % 5
        switch heartbeat {
        case 1: sendCAT("PS;VS;FA;FB;MD0;MD1;NB0;NR0;BC0;NB1;NR1;BC1;RG0;RG1;VT0;VT1;TX;VX;PR0;ML0;MG;KP;KS;")
        case 2: sendCAT("VS;FA;FB;SS04;SS05;SS06;SS08;FD001;FD002;IS0;SH0;")
        case 3: sendCAT("VS;FA;FB;SS14;SS15;SS16;SS18;FD101;FD102;IS1;SH1;")
        case 4: sendCAT("VS;FA;FB;AN0;RA0;PA0;GT0;AN1;RA1;PA1;GT1;RF0;RF1;CO00;CO02;CO10;CO12;BP00;BP10;CF000;CF001;CF100;CF101;SY;ST;AC;PC;ML0;VG;VD;AV;NL0;RL0;RL1;OS0;OS1;CT0;CT1;CN00;CN10;AS1;")
        default: sendCAT("VS;FA;FB;")
        }
    }

    private func sendCAT(_ command: String) {
        sendCAT(Array(command.utf8))
    }

    private func sendCAT(_ command: [UInt8]) {
        guard live, let cat, let session else { return }
        catSequence &+= 1
        let payload = RemoteFrame.bytes(session, count: 4) + RemoteFrame.bytes(UInt32(catSequence), count: 2)
            + [0, 0] + command
        send(RemoteFrame(device: 1, message: 0x0105, payload: payload), on: cat)
    }

    func stepFrequency(receiver: Int, direction: Int, step: UInt64) {
        guard (0...1).contains(receiver), direction != 0 else { return }
        let current = receiver == 0 ? mainFrequency : subFrequency
        guard let current else { return }
        let magnitude = step.multipliedReportingOverflow(by: UInt64(abs(direction)))
        guard !magnitude.overflow else { return }
        let target: UInt64
        if direction > 0 {
            let result = current.addingReportingOverflow(magnitude.partialValue)
            guard !result.overflow else { return }
            target = result.partialValue
        } else {
            guard current >= magnitude.partialValue else { return }
            target = current - magnitude.partialValue
        }
        tune(target, secondary: receiver == 1)
    }

    func tune(_ value: UInt64, secondary: Bool) {
        guard (30_000...75_000_000).contains(value) else { status = "Use uma frequência entre 30 kHz e 75 MHz."; return }
        let isVFOA = secondary ? !mainUsesVFOA : mainUsesVFOA
        let field = isVFOA ? "FA" : "FB"
        let digits = String(value)
        let rx = secondary ? 1 : 0
        sendCAT(field + String(repeating: "0", count: 9 - digits.count) + digits + ";" + field
                + ";SS\(rx)5;SS\(rx)6;FD\(rx)01;FD\(rx)02;")
    }

    func changeMode(_ value: String, rx: Int) {
        guard ["1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"].contains(value) else { return }
        guard (0...1).contains(rx) else { return }
        sendCAT("MD\(rx)" + value + ";MD\(rx);")
    }

    func toggleReceive(_ command: String, rx: Int = 0) {
        guard ["NB", "NR", "BC"].contains(command), (0...1).contains(rx),
              let current = receiveFlags[command + String(rx)] else { return }
        sendCAT("\(command)\(rx)\(current ? "0" : "1");\(command)\(rx);")
    }

    func setRFGain(_ gain: Int, rx: Int = 0) {
        guard rfGains[rx] != nil, (0...255).contains(gain), (0...1).contains(rx) else { return }
        sendCAT(String(format: "RG%d%03d;RG%d;", rx, gain, rx))
    }

    func setReceiveOption(_ command: String, value: Int, rx: Int = 0) {
        let key = command + String(rx)
        guard ["AN", "RA", "PA", "GT"].contains(command), receiveOptions[key] != nil,
              (0...1).contains(rx),
              (0...9).contains(value) else { return }
        sendCAT("\(command)\(rx)\(value);\(command)\(rx);")
    }

    func setRFFilter(_ filter: Int, rx: Int) {
        // The FTDX10's default RF filter layout in the original app enables 1, 3, 4 and 5.
        guard live, (0...1).contains(rx), [1, 3, 4, 5].contains(filter) else { return }
        sendCAT(String(format: "RF%d%d;RF%d;", rx, 6 - filter, rx))
    }

    func cycleRFFilter(rx: Int) {
        let enabled = [1, 3, 4, 5]
        let current = rfFilters[rx] ?? 1
        let index = enabled.firstIndex(of: current) ?? 0
        setRFFilter(enabled[(index + 1) % enabled.count], rx: rx)
    }

    func toggleTool(_ key: String) {
        guard live, let current = toolStates[key] else { return }
        let next = current == 0 ? 1 : 0
        switch key {
        // The original short click toggles the tuner relay with AC0000/1.
        // Its long-press AC0002/3 starts an automatic tune cycle that can key TX;
        // that separate action stays unavailable under the requested TX limit.
        case "TUNE": sendCAT(String(format: "AC000%d;AC;", next))
        case "VOX": sendCAT("VX\(next);VX;")
        case "MIC PROC": sendCAT("PR0\(next);PR0;")
        case "MONI": sendCAT(String(format: "ML%04d;ML0;", next))
        case "SYNC": sendCAT("SY\(next);SY;")
        case "SPLIT": sendCAT("ST\(next);ST;")
        default: break
        }
    }

    func toggleRadioPower() {
        guard live, let currentPowerOn = radioPowerOn, !powerTransition else { return }
        let target = !currentPowerOn
        powerTransition = true
        if target {
            // The original sends PS1 twice and allows the transceiver to boot.
            sendCAT("PS1;")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.live else { return }
                self.sendCAT("PS1;")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.3) { [weak self] in
                guard let self else { return }
                self.powerTransition = false
                self.sendCAT("PS;VS;FA;FB;MD0;MD1;")
            }
        } else {
            sendCAT("PS0;")
            radioPowerOn = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.powerTransition = false
            }
        }
    }

    func setPTT(_ on: Bool) {
        guard live else { return }
        sendCAT(on ? "TX1;" : "TX0;")
    }

    func setFilterShift(_ value: Int, rx: Int) {
        guard live, (0...1).contains(rx), (-1200...1200).contains(value), filterShifts[rx] != nil else { return }
        let sign = value < 0 ? "-" : "+"
        sendCAT(String(format: "IS%d0%@%04d;IS%d;", rx, sign, abs(value), rx))
    }

    func setFilterWidth(_ value: Int, rx: Int) {
        let isSSB = ["1", "2"].contains(modesByReceiver[rx] ?? "1")
        let maximum = isSSB ? 23 : 21
        guard live, (0...1).contains(rx), (1...maximum).contains(value), filterWidths[rx] != nil else { return }
        sendCAT(String(format: "SH%d0%02d;SH%d;", rx, value, rx))
    }

    func setReceiverAudioVolume(_ value: Int, rx: Int) {
        guard (0...1).contains(rx), (0...100).contains(value) else { return }
        receiverAudioVolumes[rx] = value
    }

    func toggleReceiverAudioMute(_ rx: Int) {
        guard (0...1).contains(rx) else { return }
        receiverAudioMuted[rx] = !(receiverAudioMuted[rx] ?? false)
    }

    private func applyReceiverAudioVolume(_ rx: Int) {
        guard (0...1).contains(rx) else { return }
        let muted = receiverAudioMuted[rx] ?? false
        let volume = Double(receiverAudioVolumes[rx] ?? 50) / 100
        audioPlayer.setChannelVolume(muted ? 0 : volume, channel: rx)
    }

    func toggleVCTune(_ rx: Int) {
        guard live, (0...1).contains(rx), let enabled = vctEnabled[rx] else { return }
        sendCAT("VT\(rx)\(enabled ? 0 : 1)+0;VT\(rx);")
    }

    func adjustVCTune(_ amount: Int, rx: Int) {
        guard live, (0...1).contains(rx), vctEnabled[rx] == true, (-999...999).contains(amount), amount != 0 else { return }
        sendCAT(String(format: "VT%d1%+d;VT%d;", rx, amount, rx))
    }

    func moveVCTuneSlider(to value: Int, rx: Int) {
        guard live, (0...1).contains(rx), vctEnabled[rx] == true,
              let current = vctValues[rx], (0...176).contains(value) else { return }
        let delta = value - current
        guard delta != 0 else { return }
        vctValues[rx] = value
        sendCAT(String(format: "VT%d1%+d;VT%d;", rx, delta > 0 ? 8 : -8, rx))
    }

    func setClarifier(rx: Int, receive: Bool? = nil, transmit: Bool? = nil, offset: Int? = nil) {
        guard live, (0...1).contains(rx) else { return }
        if let offset {
            guard (-9999...9999).contains(offset), clarifierOffsets[rx] != nil else { return }
            sendCAT(String(format: "CF%d01%+05d;CF%d01;", rx, offset, rx))
        } else {
            let rxOn = receive ?? clarifierRX[rx] ?? false
            let txOn = transmit ?? clarifierTX[rx] ?? false
            sendCAT("CF\(rx)00\(rxOn ? 1 : 0)\(txOn ? 1 : 0)000;CF\(rx)00;CF\(rx)01;")
        }
    }

    func setMicGain(_ value: Int) {
        guard live, (0...100).contains(value), micGain != nil else { return }
        sendCAT(String(format: "MG%03d;MG;", value))
    }

    func setFunctionValue(_ key: String, _ value: Int) {
        guard live, value >= 0 else { return }
        switch key {
        case "RF POWER":
            // The test session has a strict no-increase limit for RF power.
            guard value <= (functionSettings[key] ?? value), (5...200).contains(value) else { return }
            sendCAT(String(format: "PC%03d;PC;", value))
        case "MONI LEVEL": guard value <= 100 else { return }; sendCAT(String(format: "ML0%03d;ML0;", value))
        case "DNR LEVEL": guard value <= 15 else { return }; sendCAT(String(format: "RL0%02d;RL0;", value))
        case "NB LEVEL": guard value <= 10 else { return }; sendCAT(String(format: "NL0%03d;NL0;", value))
        case "VOX GAIN": guard value <= 100 else { return }; sendCAT(String(format: "VG%03d;VG;", value))
        case "VOX DELAY": guard value <= 33 else { return }; sendCAT(String(format: "VD%02d;VD;", value))
        case "ANTI VOX": guard value <= 100 else { return }; sendCAT(String(format: "AV%03d;AV;", value))
        case "MIC EQ": guard value <= 100 else { return }; sendCAT(String(format: "AS1%03d;AS1;", value))
        default: return
        }
    }

    func setRepeaterShift(_ value: Int, rx: Int) {
        guard live, (0...1).contains(rx), (0...2).contains(value) else { return }
        sendCAT("OS\(rx)\(value);OS\(rx);")
    }

    func setEncoderDecoder(_ value: Int, rx: Int) {
        guard live, (0...1).contains(rx), (0...2).contains(value) else { return }
        sendCAT("CT\(rx)\(value);CT\(rx);")
    }

    func setToneFrequency(_ index: Int, rx: Int) {
        guard live, (0...1).contains(rx), (0..<50).contains(index) else { return }
        sendCAT(String(format: "CN%d0%03d;CN%d0;", rx, index, rx))
    }

    func setCW(_ command: String, value: Int) {
        guard live else { return }
        switch command {
        case "KP" where (0...99).contains(value): sendCAT(String(format: "KP%02d;KP;", value))
        case "KS" where (0...56).contains(value): sendCAT(String(format: "KS%03d;KS;", value + 4))
        default: break
        }
    }

    func copyVFO(fromB: Bool) {
        guard vfoA != nil, vfoB != nil else { return }
        sendCAT(fromB ? "BA;FA;" : "AB;FB;")
    }

    func swapVFOs() {
        guard live else { return }
        // Confirmed in LAN10Remote.exe: both the VFO caption and MAIN↔SUB issue SV;.
        // The regular CAT poll updates FA/FB/VS and redraws both receiver panels.
        sendCAT("SV;")
    }

    func scopeMode(_ rx: Int) -> Int? {
        guard let value = scopeSettings[rx * 10 + 6], (0...11).contains(value) else { return nil }
        return value < 3 ? value : value / 3 - 1
    }

    func changeScopeMode(_ mode: Int, rx: Int) {
        guard let current = scopeSettings[rx * 10 + 6], let old = scopeMode(rx),
              (0...2).contains(mode), mode != old else { return }
        let value = current < 3 ? mode : current + 3 * (mode - old)
        sendCAT("SS\(rx)6\(String(value, radix: 16, uppercase: true))0000;SS\(rx)6;FD\(rx)01;FD\(rx)02;")
    }

    func changeScopeSpan(_ code: Int, rx: Int) {
        guard Self.scopeSpans.indices.contains(code), scopeSettings[rx * 10 + 5] != nil else { return }
        sendCAT("SS\(rx)5\(code)0000;SS\(rx)5;FD\(rx)01;FD\(rx)02;")
    }

    func setScopeLevel(_ level: Double, rx: Int) {
        guard (-30...30).contains(level), scopeLevel[rx] != nil else { return }
        let parameter = String(format: "%+05.1f", locale: Locale(identifier: "en_US_POSIX"), level)
        sendCAT("SS\(rx)4\(parameter);SS\(rx)4;")
    }

    func toggleScopeHold(_ rx: Int) {
        guard let hold = scopeSettings[rx * 10 + 8] else { return }
        sendCAT("SS\(rx)8\(hold == 0 ? 1 : 0)0000;SS\(rx)8;")
    }

    // LAN10Remote's Z IN button sends CatDataZeroIn("ZI{channel};").
    // This is the radio's zero-in command, not a local spectrum zoom.
    func zeroIn(_ rx: Int) {
        guard (0...1).contains(rx), live else { return }
        sendCAT("ZI\(rx);")
    }

    func toggleNotch(_ rx: Int) {
        guard (0...1).contains(rx), live else { return }
        let enable = !(filterStates[rx * 10 + 1] ?? false)
        sendCAT(String(format: "BP%05d;BP%d0;", rx * 10_000 + (enable ? 1 : 0), rx))
    }

    func toggleContAPF(_ rx: Int, apf: Bool) {
        guard (0...1).contains(rx), live else { return }
        let type = apf ? 2 : 0
        let key = rx * 10 + type
        let active = filterStates[key] ?? false
        if active {
            sendCAT(String(format: "CO%06d;CO%d%d;", rx * 100_000 + type * 10_000, rx, type))
        } else if apf {
            sendCAT(String(format: "CO%06d;CO%06d;", rx * 100_000, rx * 100_000 + 20_001))
        } else {
            sendCAT(String(format: "CO%06d;CO%06d;", rx * 100_000 + 20_000, rx * 100_000 + 1))
        }
    }

    func clearScope(_ rx: Int) {
        if rx == 0 {
            mainSpectrum.removeAll()
            bufferedMainScope.removeAll(keepingCapacity: true)
            mainScopeCount = 0
        } else {
            subSpectrum.removeAll()
            bufferedSubScope.removeAll(keepingCapacity: true)
            subScopeCount = 0
        }
    }

    func disconnect(result: String = "Conexão encerrada.") {
        if live && transmitting { sendCAT("TX0;") }
        guard let connection = channel, let session else { finish(result); return }
        self.session = nil
        live = false
        polling?.invalidate()
        polling = nil
        meterPolling?.invalidate()
        meterPolling = nil
        cat?.stateUpdateHandler = nil
        cat?.cancel()
        cat = nil
        closeScope()
        let payload = [UInt8(1)] + RemoteFrame.bytes(session, count: 4) + [0, 0, 0, 0]
        connection.send(content: encode(RemoteFrame(device: 0, message: 0x0102, payload: payload)),
                        completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, self.channel === connection else { return }
            self.finish(error.map { "Logout: \($0.localizedDescription)" } ?? result)
        })
    }

    private func encode(_ frame: RemoteFrame) -> Data {
        sequence &+= 1
        var key = sequence ^ (sequence << 13)
        key ^= key >> 17
        key ^= key << 15
        return frame.encode(sequence: UInt16(truncatingIfNeeded: key))
    }

    private func send(_ frame: RemoteFrame, on connection: NWConnection) {
        connection.send(content: encode(frame), completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, let error else { return }
            if self.scope === connection { self.scopeStatus = "Espectro: \(error.localizedDescription)"; return }
            if self.audio === connection { self.audioStatus = "Áudio: \(error.localizedDescription)"; return }
            guard self.channel === connection || self.cat === connection else { return }
            if self.cat === connection { self.disconnect(result: error.localizedDescription) }
            else { self.finish(error.localizedDescription) }
        })
    }

    private func finish(_ message: String) {
        channel?.stateUpdateHandler = nil
        channel?.cancel()
        channel = nil
        cat?.stateUpdateHandler = nil
        cat?.cancel()
        cat = nil
        closeScope()
        session = nil
        authenticated = false
        live = false
        polling?.invalidate()
        polling = nil
        meterPolling?.invalidate()
        meterPolling = nil
        busy = false
        status = message
    }

    private func closeScope() {
        scope?.stateUpdateHandler = nil
        scope?.cancel()
        scope = nil
        audio?.stateUpdateHandler = nil
        audio?.cancel()
        audio = nil
        audioPlayer.stop()
        audioStatus = "Áudio desconectado"
        scopeStatus = "Espectro desconectado"
        mainSpectrum.removeAll()
        subSpectrum.removeAll()
        audioScope.removeAll()
    }
}

struct RemoteView: View {
    private enum PanelLayout: String, CaseIterable {
        case stackedLeft = "Empilhado · controles à esquerda"
        case stackedScope = "Empilhado · só espectro"
        case stacked = "Empilhado · controles à direita"
        case sideTop = "Lado a lado · controles acima"
        case sideScope = "Lado a lado · só espectro"
        case side = "Lado a lado · controles abaixo"

        var sideBySide: Bool { self == .side || self == .sideTop || self == .sideScope }
        var scopeOnly: Bool { self == .sideScope || self == .stackedScope }
        var symbol: String {
            switch self {
            case .stackedLeft: return "rectangle.lefthalf.inset.filled"
            case .stackedScope: return "rectangle.split.1x2"
            case .stacked: return "rectangle.righthalf.inset.filled"
            case .sideTop: return "rectangle.tophalf.inset.filled"
            case .sideScope: return "rectangle.split.2x1"
            case .side: return "rectangle.bottomhalf.inset.filled"
            }
        }
    }
    @Environment(\.openWindow) private var openWindow
    @StateObject private var remote = RemoteConnection()
    @StateObject private var sessionCredentials = RemoteSessionCredentials.shared
    @AppStorage("remoteHost") private var host = "192.168.2.10"
    @AppStorage("remoteControlPort") private var port = "50000"
    @AppStorage("remoteCATPort") private var catPort = "50001"
    @AppStorage("remoteAudioPort") private var audioPort = "50002"
    @AppStorage("remoteScopePort") private var scopePort = "50003"
    @AppStorage("remoteUser") private var user = "admin"
    @AppStorage("remoteModel") private var model = "FTDX10"
    @AppStorage("remoteAudioQuality") private var quality = "PCM (16 kHz)"
    @AppStorage("remoteSendBuffer") private var sendBuffer = 200
    @AppStorage("remoteReceiveBuffer") private var receiveBuffer = 100
    @AppStorage("remoteQMBItems") private var qmbItemsJSON = "[]"
    @AppStorage("remoteQMBCount") private var qmbItemLimit = 5
    @AppStorage("remoteMainMeterType") private var mainMeterType = 0
    @AppStorage("remoteSubMeterType") private var subMeterType = 0
    @AppStorage("remoteMainMeterAnalog") private var mainMeterAnalog = false
    @AppStorage("remoteSubMeterAnalog") private var subMeterAnalog = false
    @AppStorage("remoteFastFrequencyStep") private var fastFrequencyStep: Int = 1_000
    @AppStorage("remoteTuningFrequencyStep") private var tuningFrequencyStep: Int = 1
    @State private var scopeWheelRemainder: [Int: Double] = [:]
    // Meter index order is read from meterGetTypeValue in the original IL.
    private let meterKinds = ["PO", "ALC", "SWR", "COMP", "ID", "VDD", "TEMP"]
    @State private var password = ""
    @State private var showingSetup = false
    @State private var gainDraft: Double?
    @State private var layout = PanelLayout.stacked
    @State private var main3DSS = false
    @State private var sub3DSS = false
    @State private var mainSpeed = 1
    @State private var subSpeed = 1
    @State private var mainMulti = false
    @State private var subMulti = false
    @State private var mainMultiLayout = 1
    @State private var subMultiLayout = 1
    @State private var suppressMainMultiClick = false
    @State private var suppressSubMultiClick = false
    // MONO selects one receiver for the full scope area. Toggling the same
    // receiver's button again restores both MAIN and SUB.
    @State private var monoChannel: Int?
    @State private var mainDivision = 0
    @State private var subDivision = 0
    @State private var mainMarker = true
    @State private var subMarker = true
    @State private var mainAverage = 1
    @State private var subAverage = 1
    @State private var mainPeak = 1
    @State private var subPeak = 1
    @State private var mainPalette = 5
    @State private var subPalette = 13
    @State private var mainDirectPalette = 5
    @State private var mainNarrowPalette = 13
    @State private var subDirectPalette = 5
    @State private var subNarrowPalette = 13
    @State private var mainColorMemory = [5, 13, 5, 13, 5, 13]
    @State private var subColorMemory = [5, 13, 5, 13, 5, 13]
    @State private var mainSensitive2D = true
    @State private var subSensitive2D = true
    @State private var mainSensitive3D = true
    @State private var subSensitive3D = true
    @State private var scopeMenu: Int?
    @State private var funcMenu: Int?
    @State private var funcSelection: [Int: String] = [:]
    @State private var choosingLayout = false
    @State private var showingRoadmap = false
    @State private var showingSpeedPitch = false
    @State private var showingMicGain = false
    @State private var activePTTChannel: Int?
    @State private var filterPopover: Int?
    @State private var filterEditMode: [Int: Int] = [:]
    @State private var clarifierPopover: Int?
    @State private var qmbPopup: Int?
    private let panelBackground = Color(red: 0.10, green: 0.13, blue: 0.18)
    private let scopeBackground = Color(red: 0.045, green: 0.07, blue: 0.10)
    private let instrumentAccent = Color(red: 0.42, green: 0.86, blue: 0.79)
    private let fastFrequencySteps: [(Int, String)] = [
        (1_000, "1 kHz"), (2_500, "2.5 kHz"), (5_000, "5 kHz"), (6_250, "6.25 kHz"),
        (9_000, "9 kHz"), (10_000, "10 kHz"), (12_500, "12.5 kHz"), (20_000, "20 kHz"), (25_000, "25 kHz")
    ]
    private let tuningFrequencySteps: [(Int, String)] = [
        (1, "1 Hz"), (5, "5 Hz"), (10, "10 Hz"), (50, "50 Hz"), (100, "100 Hz"), (500, "500 Hz")
    ]
    // The original AFreqCtrl sends the field under the pointer: MHz, 100 kHz,
    // 10 kHz, 1 kHz, 100 Hz, 10 Hz, or 1 Hz. Keep digit tuning independent
    // from the FAST/TUNING steps used by the spectrum wheel.
    private let frequencyDigitSteps: [UInt64] = [100_000, 10_000, 1_000, 100, 10, 1]
    private let modes: [(String, String)] = [
        // CAT codes and display order copied from the original ModeConverter table.
        ("1", "LSB"), ("2", "USB"), ("7", "CW-L"), ("3", "CW-U"),
        ("5", "AM"), ("D", "AM-N"), ("4", "FM"), ("B", "FM-N"),
        ("8", "DATA-L"), ("C", "DATA-U"), ("A", "DATA-FM"), ("F", "D-FM-N"),
        ("6", "RTTY-L"), ("9", "RTTY-U"), ("E", "PSK")
    ]

    var body: some View {
        GeometryReader { window in
            let viewportHeight = max(250, window.size.height - 150)
            let visibleReceiverCount = monoChannel == nil ? 2 : 1
            let receiverHeight = max(190, layout.sideBySide ? viewportHeight :
                                     (viewportHeight - CGFloat(visibleReceiverCount - 1) * 6) / CGFloat(visibleReceiverCount))
            let plotHeight = max(115, receiverHeight - 62)
            VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title2).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SCU-LAN10 Remote").font(.title2.weight(.semibold))
                    Text("\(model)  /  \(host)").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button { choosingLayout.toggle() } label: {
                    Label("Layout", systemImage: "rectangle.split.2x1")
                }.fixedSize().popover(isPresented: $choosingLayout) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(47)), count: 3), spacing: 10) {
                        ForEach(PanelLayout.allCases, id: \.self) { item in
                            Button {
                                layout = item
                                choosingLayout = false
                            } label: {
                                Image(systemName: item.symbol).font(.title2).frame(width: 38, height: 29)
                                    .foregroundStyle(item == layout ? instrumentAccent : Color.primary)
                            }.help(item.rawValue).accessibilityLabel(item.rawValue)
                        }
                    }.padding(12)
                }
                Button { openWindow(id: "settings") } label: {
                    Label("Configuração", systemImage: "gearshape")
                }
                if remote.busy {
                    Button(remote.live ? "Desconectar" : "Cancelar") { remote.disconnect() }
                } else {
                    Button { showingSetup = true } label: {
                        Label("Conectar", systemImage: "network")
                    }.buttonStyle(.borderedProminent)
                }
            }.padding(.horizontal, 14).padding(.vertical, 9)
            HStack(spacing: 9) {
                Button { showingRoadmap = true } label: { Label("Áudio", systemImage: "speaker.wave.2") }
                Spacer()
                Button { remote.toggleRadioPower() } label: {
                    Image(systemName: "power")
                        .foregroundStyle(remote.radioPowerOn == false ? Color.secondary : Color.red)
                }
                .disabled(!remote.live || remote.radioPowerOn == nil)
                .help("Liga ou desliga o transceptor pelo CAT (PS0/PS1).")
                Button(remote.live ? "REMOTE · ON" : "REMOTE") {
                    if remote.live { remote.disconnect() } else { showingSetup = true }
                }
                .tint(remote.live ? .red : nil)
                toolButton("TUNE")
                toolButton("VOX")
                Button("MIC GAIN") { showingMicGain.toggle() }
                    .disabled(!remote.live)
                    .popover(isPresented: $showingMicGain) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("MIC GAIN  •  \(remote.micGain ?? 0)").font(.headline)
                            Slider(value: Binding(get: { Double(remote.micGain ?? 50) },
                                                  set: { remote.setMicGain(Int($0.rounded())) }), in: 0...100, step: 1)
                                .disabled(remote.micGain == nil)
                            Button("PROC  \((remote.toolStates["MIC PROC"] ?? 0) > 0 ? "ON" : "OFF")") {
                                remote.toggleTool("MIC PROC")
                            }.disabled(remote.toolStates["MIC PROC"] == nil)
                        }.padding(14).frame(width: 230)
                    }
                toolButton("MONI")
                Button("SPEED/PITCH") { showingSpeedPitch.toggle() }
                    .disabled(!remote.live).popover(isPresented: $showingSpeedPitch) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("CW SPEED  •  \(remote.toolStates["CW SPEED"] ?? 4) WPM")
                            Slider(value: Binding(get: { Double((remote.toolStates["CW SPEED"] ?? 8) - 4) },
                                                  set: { remote.setCW("KS", value: Int($0.rounded())) }), in: 0...56, step: 1)
                            Text("CW PITCH  •  \(300 + (remote.toolStates["CW PITCH"] ?? 0) * 10) Hz")
                            Slider(value: Binding(get: { Double(remote.toolStates["CW PITCH"] ?? 0) },
                                                  set: { remote.setCW("KP", value: Int($0.rounded())) }), in: 0...75, step: 1)
                        }.padding(16).frame(width: 280)
                    }
                toolButton("SYNC")
                toolButton("SPLIT")
            }.controlSize(.small).padding(.horizontal, 14).padding(.bottom, 8)
            Divider()
            ScrollView {
                Group {
                    if layout.sideBySide {
                        HStack(alignment: .top, spacing: 12) {
                            if monoChannel == nil || monoChannel == 0 { receiver(false, plotHeight: plotHeight) }
                            if monoChannel == nil || monoChannel == 1 { receiver(true, plotHeight: plotHeight) }
                        }
                    } else {
                        VStack(spacing: 6) {
                            if monoChannel == nil || monoChannel == 0 { receiver(false, plotHeight: plotHeight) }
                            if monoChannel == nil || monoChannel == 1 { receiver(true, plotHeight: plotHeight) }
                        }
                    }
                }.padding(6)
            }
            // The receiver plots and frequency readouts own their scroll-wheel
            // gestures (the original remote tunes from those surfaces). Keep
            // the enclosing scroll view from stealing that wheel event.
            .background(scopeBackground)
            .scrollDisabled(true)
            Divider()
            HStack(spacing: 8) {
                if remote.busy && !remote.live { ProgressView().controlSize(.small) }
                Circle().fill(remote.live ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(remote.status).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
            }.padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(panelBackground)
        .environment(\.colorScheme, .dark)
        .tint(instrumentAccent)
        .frame(minWidth: layout.sideBySide ? 1020 : 910, idealWidth: 1110, minHeight: 620, idealHeight: 780)
        }
        .sheet(isPresented: $showingSetup) { connectionSetup }
        .sheet(isPresented: $showingRoadmap) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Áudio remoto").font(.title2)
                Text(remote.audioStatus).foregroundStyle(.secondary)
                Slider(value: $remote.audioVolume, in: 0...1) { Text("Volume de recepção") }
                Toggle("Silenciar", isOn: $remote.audioMuted)
                Button("Fechar") { showingRoadmap = false }.keyboardShortcut(.cancelAction)
            }.padding(24).frame(width: 380)
        }
        .onChange(of: remote.authenticated) { isAuthenticated in
            if !isAuthenticated { sessionCredentials.password = "" }
        }
        .onDisappear {
            if activePTTChannel != nil { remote.setPTT(false); activePTTChannel = nil }
            if remote.busy { remote.disconnect() }
        }
    }

    private func receiver(_ secondary: Bool, plotHeight: CGFloat) -> some View {
        let title = secondary ? "SUB" : "MAIN"
        let frequency = secondary ? remote.subFrequency : remote.mainFrequency
        return Group {
            if layout.scopeOnly {
                VStack(spacing: 4) {
                    spectrum(title, plotHeight: plotHeight)
                    let multiEnabled = secondary ? subMulti : mainMulti
                    let multiLayout = secondary ? subMultiLayout : mainMultiLayout
                    if multiEnabled && multiLayout == 2 {
                        VStack(spacing: 3) {
                            audioPlot("OSCILLOSCOPE \(title)", values: oscSamples(secondary ? 1 : 0),
                                      kind: .oscilloscope, detail: "10 ms/Div")
                            audioPlot("AF-FFT \(title)", values: fftSamples(secondary ? 1 : 0),
                                      kind: .fft, detail: "ATT 10 dB")
                        }
                    }
                }
            } else if layout.sideBySide {
                VStack(spacing: 12) {
                    if layout == .sideTop { receiverControls(secondary, frequency: frequency).padding(8) }
                    spectrum(title, plotHeight: plotHeight)
                    if layout == .side { receiverControls(secondary, frequency: frequency).padding(8) }
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    if layout == .stackedLeft {
                        receiverControls(secondary, frequency: frequency).padding(10).frame(width: 335)
                        Divider()
                    }
                    spectrum(title, plotHeight: plotHeight)
                    if layout == .stacked {
                        Divider()
                        receiverControls(secondary, frequency: frequency)
                            .padding(10).frame(width: 335, alignment: .topLeading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.10)) }
    }

    private func spectrum(_ title: String, plotHeight: CGFloat) -> some View {
        let main = title == "MAIN"
        let rx = main ? 0 : 1
        let multi = main ? $mainMulti : $subMulti
        let markerEnabled = main ? mainMarker : subMarker
        let average = main ? mainAverage : subAverage
        let peak = main ? mainPeak : subPeak
        let palette = main ? mainPalette : subPalette
        let is3DSS = main ? $main3DSS : $sub3DSS
        let speed = main ? $mainSpeed : $subSpeed
        let division = main ? $mainDivision : $subDivision
        let split = [0.40, 0.54, 0.68][division.wrappedValue]
        let decimation = [1, 3, 2, 4, 5, 6][speed.wrappedValue]
        let current = main ? remote.mainSpectrum : remote.subSpectrum
        let frameCount = main ? remote.mainScopeCount : remote.subScopeCount
        let frameGroup = [1, 10, 5, 15, 15, 20][speed.wrappedValue]
        let waterfallHeight = min(240, 600 / frameGroup)
        let waterfallSource = waterfallRows(current, count: frameCount, group: frameGroup,
                                            height: waterfallHeight, zoom: false)
        let cropped = current.suffix(28)
        let smoothed = cropped.enumerated().map { index, bins in
            let count = min(index + 1, average)
            guard count > 1 else { return bins }
            let window = cropped[(index + 1 - count)...index]
            return bins.indices.map { bin in
                UInt8(window.reduce(0) { $0 + Int($1[bin]) } / count)
            }
        }
        let samples = smoothed.enumerated().compactMap { index, bins in
            (cropped.count - index - 1).isMultiple(of: decimation) ? bins : nil
        }
        let spanCode = remote.scopeSettings[rx * 10 + 5]
        let widthHz = spanCode.flatMap { RemoteConnection.scopeSpans.indices.contains($0) ? RemoteConnection.scopeSpans[$0] * 1000 : nil }
        let freq = (main ? remote.mainFrequency : remote.subFrequency).map { Int(clamping: $0) }
        let mode = remote.scopeMode(rx)
        let hold = remote.scopeSettings[rx * 10 + 8]
        let left = widthHz.flatMap { width in
            mode == 0 ? freq.map { $0 - width / 2 } : mode.flatMap { remote.scopeStarts[rx * 10 + $0] }
        }
        let visibleLeft = left
        let visibleWidth = widthHz
        let marker = visibleLeft.flatMap { start in visibleWidth.flatMap { width in freq.map { Double($0 - start) / Double(width) } } }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(title).font(.system(.headline, design: .monospaced).weight(.bold))
                    .foregroundStyle(instrumentAccent)
                Spacer()
                Menu {
                    ForEach(Array(["CENTER", "CURSOR", "FIX"].enumerated()), id: \.offset) { item in
                        Button(item.element) { remote.changeScopeMode(item.offset, rx: rx) }
                    }
                } label: { Text(mode.map { ["CENTER", "CURSOR", "FIX"][$0] } ?? "CENTER/FIX") }
                    .fixedSize().disabled(!remote.live || mode == nil)
                if !layout.sideBySide {
                    Picker("Velocidade do histórico", selection: speed) {
                        Text("SLOW 1").tag(5)
                        Text("SLOW 2").tag(3)
                        Text("FAST 1").tag(1)
                        Text("FAST 2").tag(2)
                        Text("FAST 3").tag(0)
                    }.labelsHidden().fixedSize().help("Ajusta a cadência de amostras exibidas.")
                }
                Menu {
                    ForEach(Array(RemoteConnection.scopeSpans.enumerated()), id: \.offset) { item in
                        Button("\(item.element) kHz") { remote.changeScopeSpan(item.offset, rx: rx) }
                    }
                } label: { Text(widthHz.map { "SPAN \($0 / 1000)k" } ?? "SPAN") }
                    .fixedSize().disabled(!remote.live || widthHz == nil)
                Button("3DSS") { is3DSS.wrappedValue.toggle() }
                    .buttonStyle(.bordered)
                    .tint(is3DSS.wrappedValue ? instrumentAccent : .white)
                Button("MONO") {
                    let selected = main ? 0 : 1
                    monoChannel = monoChannel == selected ? nil : selected
                }
                .buttonStyle(.bordered)
                .tint(monoChannel == (main ? 0 : 1) ? .red : .white)
                Button("MULTI") {
                    let suppressed = main ? suppressMainMultiClick : suppressSubMultiClick
                    if suppressed {
                        if main { suppressMainMultiClick = false } else { suppressSubMultiClick = false }
                    } else {
                        multi.wrappedValue.toggle()
                    }
                }
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    if multi.wrappedValue {
                        if main { mainMultiLayout = mainMultiLayout == 1 ? 2 : 1 }
                        else { subMultiLayout = subMultiLayout == 1 ? 2 : 1 }
                    } else {
                        multi.wrappedValue = true
                    }
                    if main { suppressMainMultiClick = true } else { suppressSubMultiClick = true }
                })
                .buttonStyle(.bordered)
                .tint(multi.wrappedValue ? instrumentAccent : .white)
                .help("Clique para ativar/desativar MULTI; mantenha pressionado para alternar o layout original.")
                Button(hold == 1 ? "RETOMAR" : "HOLD") { remote.toggleScopeHold(rx) }
                    .tint(hold == 1 ? instrumentAccent : .white)
                    .disabled(!remote.live || hold == nil)
                Button("Z IN") { remote.zeroIn(rx) }
                    .disabled(!remote.live)
                Button("S.MENU") { scopeMenu = rx }
                    .popover(isPresented: Binding(get: { scopeMenu == rx }, set: { if !$0 { scopeMenu = nil } })) {
                        scopeOptions(rx)
                    }
                Button("FUNC") { funcMenu = rx }
                    .buttonStyle(.bordered)
                    .tint(instrumentAccent)
                    .popover(isPresented: Binding(get: { funcMenu == rx }, set: { if !$0 { funcMenu = nil; funcSelection[rx] = nil } })) {
                        functionMenu(rx)
                    }
            }.controlSize(.small).padding(.horizontal, 9).padding(.vertical, 5).tint(.white)
            Divider()
            GeometryReader { geometry in ZStack {
                scopeBackground
                Canvas { context, size in
                    var grid = Path()
                    for index in 1..<10 {
                        let x = size.width * Double(index) / 10
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for index in 1..<5 {
                        let y = size.height * Double(index) / 5
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(instrumentAccent.opacity(0.13)), lineWidth: 1)
                    drawWaterfall(context, size: size, rows: waterfallSource, height: waterfallHeight,
                                  split: split, palette: palette,
                                  sensitivity: main ? mainSensitive2D : subSensitive2D)
                    let showHistory = is3DSS.wrappedValue
                    let lines = showHistory ? Array(samples.suffix(20)) : Array(samples.suffix(1))
                    for (index, line) in lines.enumerated() {
                        let age = Double(lines.count - 1 - index)
                        let inset = age * size.width * 0.006
                        let baseline = size.height * (split - 0.02) - age * size.height * (showHistory ? 0.014 : 0)
                        let width = size.width - inset * 2
                        var trace = Path()
                        for (bin, level) in line.enumerated() {
                            let x = inset + width * Double(bin) / Double(line.count - 1)
                            let sensitive = is3DSS.wrappedValue
                                ? (main ? mainSensitive3D : subSensitive3D) : (main ? mainSensitive2D : subSensitive2D)
                            let normalized = min(1, Double(level) / 255 * (sensitive ? 1.22 : 1))
                            let y = baseline - normalized * size.height * (split - 0.08)
                            let point = CGPoint(x: x, y: y)
                            if bin == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
                        }
                        if age == 0 {
                            var fill = trace
                            fill.addLine(to: CGPoint(x: size.width, y: baseline))
                            fill.addLine(to: CGPoint(x: 0, y: baseline))
                            fill.closeSubpath()
                            context.fill(fill, with: .color(instrumentAccent.opacity(0.18)))
                        }
                        let color = age == 0 ? instrumentAccent : Color(red: 0.43, green: 0.49, blue: 1)
                        context.stroke(trace, with: .color(color.opacity(age == 0 ? 0.96 : 0.30)), lineWidth: 1)
                    }
                    if peak > 1, let newest = samples.last {
                        let window = Array(samples.suffix(peak * 3))
                        var envelope = Path()
                        for bin in newest.indices {
                            let level = window.map { $0[bin] }.max() ?? 0
                            let x = size.width * Double(bin) / Double(newest.count - 1)
                            let base = split - 0.02
                            let y = size.height * (base - Double(level) / 255 * (split - 0.08))
                            let point = CGPoint(x: x, y: y)
                            if bin == 0 { envelope.move(to: point) } else { envelope.addLine(to: point) }
                        }
                        context.stroke(envelope, with: .color(.yellow.opacity(0.65)), lineWidth: 0.8)
                    }
                    if markerEnabled, let marker, (0...1).contains(marker) {
                        var line = Path()
                        let x = marker * size.width
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(.yellow.opacity(0.9)), lineWidth: 1)
                    }
                }
                if samples.isEmpty {
                    Label(remote.scopeStatus, systemImage: "waveform.path")
                        .font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                guard remote.live else { return }
                if tap.location.y > split * geometry.size.height {
                    division.wrappedValue = (division.wrappedValue + 1) % 3
                    return
                }
                guard let actualWidth = visibleWidth, let origin = visibleLeft, geometry.size.width > 0 else { return }
                let fraction = min(1, max(0, tap.location.x / geometry.size.width))
                let target = origin + Int((Double(actualWidth) * fraction).rounded(.toNearestOrEven))
                if target > 0 { remote.tune(UInt64(target), secondary: !main) }
            })
            .help(visibleLeft == nil ? "Aguarde a faixa confirmada pelo rádio." : "Clique no gráfico para sintonizar.")
            }.frame(height: multi.wrappedValue && (main ? mainMultiLayout : subMultiLayout) == 1
                    ? min(137, max(92, plotHeight * 0.58)) : plotHeight).clipped()
                .overlay {
                    MouseWheelCatcher { event in
                        let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 8 : event.deltaY
                        var remainder = scopeWheelRemainder[rx, default: 0] + rawDelta
                        let steps = Int(remainder.rounded(.towardZero))
                        if steps != 0 {
                            let step = event.modifierFlags.contains(.shift) ? fastFrequencyStep : tuningFrequencyStep
                            remote.stepFrequency(receiver: rx, direction: steps, step: UInt64(max(1, step)))
                            remainder -= Double(steps)
                        }
                        scopeWheelRemainder[rx] = remainder
                    }
                }
                .contextMenu { frequencyStepContextMenu }
                .accessibilityLabel("Espectro \(title). \(remote.scopeStatus)")
            HStack {
                ForEach([-2, -1, 0, 1, 2], id: \.self) { tick in
                    Text(visibleLeft.flatMap { start in visibleWidth.map { (start + (tick + 2) * $0 / 4).formatted() } }
                         ?? (tick == 0 ? "Frequência em Hz" : "—"))
                        .frame(maxWidth: .infinity)
                }
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .padding(.vertical, 5).background(scopeBackground.opacity(0.7))
            if multi.wrappedValue && (main ? mainMultiLayout : subMultiLayout) == 1 {
                HStack(spacing: 1) {
                    audioPlot("OSCILLOSCOPE \(title)", values: oscSamples(rx), kind: .oscilloscope,
                              detail: "10 ms/Div")
                    audioPlot("AF-FFT \(title)", values: fftSamples(rx), kind: .fft,
                              detail: "ATT 10 dB")
                }
            }
        }.frame(maxWidth: .infinity)
    }

    private func waterfallRows(_ frames: [[UInt8]], count: Int, group: Int, height: Int,
                               zoom: Bool) -> [[UInt8]] {
        guard let last = frames.last else { return [] }
        let range = zoom ? (last.count / 4)..<(3 * last.count / 4) : last.indices
        // Preserve group boundaries as new frames arrive. Old rows do not
        // change their amplitudes unless the display settings change.
        var end = frames.count - count % group
        var rows: [[UInt8]] = []
        while rows.count < height && end >= group {
            let window = frames[(end - group)..<end]
            var line = Array(window.last![range])
            for earlier in window.dropLast() where earlier.count == last.count {
                for (bin, index) in range.enumerated() {
                    line[bin] = max(line[bin], earlier[index])
                }
            }
            rows.append(line)
            end -= group
        }
        return rows
    }

    private func drawWaterfall(_ context: GraphicsContext, size: CGSize, rows: [[UInt8]], height: Int,
                               split: Double, palette: Int, sensitivity: Bool) {
        let rect = CGRect(x: 0, y: size.height * split, width: size.width, height: size.height * (1 - split))
        context.fill(Path(rect), with: .color(Color(red: 0.015, green: 0.022, blue: 0.032)))
        guard let width = rows.first?.count, width >= 2 else { return }
        let lut = waterfallPalette(palette, sensitive: sensitivity)
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for (row, bins) in rows.prefix(height).enumerated() where bins.count == width {
            for (x, level) in bins.enumerated() {
                let offset = (row * width + x) * 3
                let color = lut[Int(level)]
                pixels[offset] = color.0
                pixels[offset + 1] = color.1
                pixels[offset + 2] = color.2
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return }
        context.draw(Image(decorative: image, scale: 1, orientation: .up).interpolation(.none), in: rect)
    }

    private func waterfallPalette(_ palette: Int, sensitive: Bool) -> [(UInt8, UInt8, UInt8)] {
        let hues = [0.64, 0.69, 0, 0.08, 0.01, 0.74, 0.83, 0.91, 0.58, 0.42, 0.11,
                    0.01, 0.65, 0.79, 0.88, 0.57, 0.43, 0.10]
        let hue = hues[min(hues.count - 1, max(0, palette - 1))]
        return (0...255).map { index in
            let level = min(1, Double(index + (sensitive ? 12 : 0)) / 255)
            let fadeToWhite = max(0, (level - 0.77) / 0.23)
            let color = NSColor(calibratedHue: hue, saturation: palette == 3 ? 0 : 1 - fadeToWhite,
                                brightness: pow(level, 1.10), alpha: 1)
            let rgb = color.usingColorSpace(.deviceRGB) ?? .black
            return (UInt8(clamping: Int(rgb.redComponent * 255)), UInt8(clamping: Int(rgb.greenComponent * 255)),
                    UInt8(clamping: Int(rgb.blueComponent * 255)))
        }
    }

    private func scopeOptions(_ rx: Int) -> some View {
        let main = rx == 0
        let peak = main ? $mainPeak : $subPeak
        let directPalette = Binding<Int>(get: { main ? mainDirectPalette : subDirectPalette }, set: {
            if main { mainDirectPalette = $0; mainPalette = $0 } else { subDirectPalette = $0; subPalette = $0 }
        })
        let narrowPalette = Binding<Int>(get: { main ? mainNarrowPalette : subNarrowPalette }, set: {
            if main { mainNarrowPalette = $0 } else { subNarrowPalette = $0 }
        })
        let levelLabel = remote.scopeLevel[rx].map { String(format: "%+.1f dB", $0) } ?? "—"
        let level = Binding<Double>(get: { remote.scopeLevel[rx] ?? 12 }, set: { remote.setScopeLevel($0, rx: rx) })
        return VStack(spacing: 5) {
            HStack {
                Text(main ? "MAIN" : "SUB").foregroundStyle(instrumentAccent)
                Spacer()
                Text("SCOPE MENU").font(.system(size: 13, weight: .black, design: .monospaced))
                Spacer()
                Button { scopeMenu = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }.padding(.horizontal, 7).frame(height: 22).background(.black)
            HStack(spacing: 4) {
                menuGroup("MARKER") { Toggle("", isOn: main ? $mainMarker : $subMarker).labelsHidden().tint(instrumentAccent) }
                menuGroup("PEAK") { Slider(value: Binding(get: { Double(peak.wrappedValue - 1) }, set: { peak.wrappedValue = Int($0.rounded()) + 1 }), in: 0...4, step: 1) }
                menuGroup("LEVEL  \(levelLabel)") { Slider(value: level, in: -30...30, step: 1).disabled(!remote.live) }
                menuGroup("AVERAGING") { Picker("", selection: main ? $mainAverage : $subAverage) { ForEach([1,2,4,8], id: \.self) { Text($0 == 1 ? "OFF" : "\($0)").tag($0) } }.labelsHidden().pickerStyle(.segmented) }
            }.frame(height: 52)
            HStack {
                Toggle("2D HIGH SENSITIVITY", isOn: main ? $mainSensitive2D : $subSensitive2D)
                Toggle("3DSS HIGH SENSITIVITY", isOn: main ? $mainSensitive3D : $subSensitive3D)
            }.font(.system(size: 10, weight: .bold)).tint(instrumentAccent).padding(.horizontal, 6).background(.black)
            HStack { Text("COLOR").font(.system(size: 11, weight: .black, design: .monospaced)); Spacer(); Image(systemName: "chevron.up") }
                .padding(.horizontal, 8).frame(height: 18).background(.black)
            VStack(spacing: 5) {
                HStack { ForEach(0..<3, id: \.self) { slot in
                    Button("M-\(slot + 1)") { recallColorMemory(slot, rx: rx) }
                        .contextMenu { Button("Salvar cores atuais neste M-\(slot + 1)") { saveColorMemory(slot, rx: rx) } }
                        .buttonStyle(.bordered).frame(width: 54).help("Clique: recuperar cores salvas; segure: salvar as cores atuais")
                }; Spacer(); Text("DIRECT SAMPLING SDR").font(.system(size: 10, weight: .bold, design: .monospaced)) }
                paletteGrid(1...11, selection: directPalette)
                Text("NARROW BAND SDR").font(.system(size: 10, weight: .bold, design: .monospaced)).frame(maxWidth: .infinity).background(.black)
                paletteGrid(12...18, selection: narrowPalette)
            }.padding(5).background(Color(white: 0.24))
        }.padding(4).frame(width: 500).background(Color(white: 0.72)).foregroundStyle(.white)
    }

    private func menuGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 3) { Text(title).font(.system(size: 9, weight: .bold, design: .monospaced)); content().frame(maxWidth: .infinity) }
            .padding(4).frame(maxWidth: .infinity).background(Color(white: 0.17))
    }

    private func paletteGrid(_ range: ClosedRange<Int>, selection: Binding<Int>) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
            ForEach(range, id: \.self) { index in
                Button { selection.wrappedValue = index } label: {
                    HStack { if selection.wrappedValue == index { Image(systemName: "checkmark").font(.caption.bold()) }; Spacer(minLength: 0); Text(String(index)).font(.system(size: 11, weight: .bold, design: .monospaced)) }
                        .padding(.horizontal, 4).frame(height: 26).foregroundStyle(.white)
                        .background(LinearGradient(colors: paletteColors(index), startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(selection.wrappedValue == index ? 0.9 : 0.3), lineWidth: 1))
                }.buttonStyle(.plain)
            }
        }
    }

    private func paletteColors(_ index: Int) -> [Color] {
        let hues: [Double] = [0.70,0.63,0.00,0.08,0.01,0.74,0.83,0.91,0.58,0.42,0.11,0.01,0.65,0.79,0.88,0.57,0.43,0.10]
        let hue = hues[max(0, min(hues.count - 1, index - 1))]
        return [Color(hue: hue, saturation: 0.95, brightness: 0.95), Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.95, brightness: 0.65)]
    }

    private func saveColorMemory(_ slot: Int, rx: Int) {
        guard (0..<3).contains(slot) else { return }
        let direct = rx == 0 ? mainDirectPalette : subDirectPalette
        let narrow = rx == 0 ? mainNarrowPalette : subNarrowPalette
        if rx == 0 { mainColorMemory[slot * 2] = direct; mainColorMemory[slot * 2 + 1] = narrow }
        else { subColorMemory[slot * 2] = direct; subColorMemory[slot * 2 + 1] = narrow }
    }

    private func recallColorMemory(_ slot: Int, rx: Int) {
        guard (0..<3).contains(slot) else { return }
        let memory = rx == 0 ? mainColorMemory : subColorMemory
        let direct = memory[slot * 2]
        let narrow = memory[slot * 2 + 1]
        if rx == 0 { mainDirectPalette = direct; mainPalette = direct; mainNarrowPalette = narrow }
        else { subDirectPalette = direct; subPalette = direct; subNarrowPalette = narrow }
    }

    private func functionMenu(_ rx: Int) -> some View {
        let labels = ["RF POWER", "MONI LEVEL", "DNR LEVEL", "NB LEVEL", "VOX GAIN", "VOX DELAY", "ANTI VOX",
                      "MEM CH", "M-GROUP", "R. FIL", "RPT", "MIC EQ", "ENC/DEC", "TONE FREQ", "QMB LIST"]
        let values = ["RF POWER": "W", "MONI LEVEL": "", "DNR LEVEL": "", "NB LEVEL": "", "VOX GAIN": "", "ANTI VOX": ""]
        let adjustable: Set<String> = ["RF POWER", "MONI LEVEL", "DNR LEVEL", "NB LEVEL", "VOX GAIN", "VOX DELAY", "ANTI VOX", "MEM CH", "M-GROUP", "R. FIL", "RPT", "MIC EQ", "ENC/DEC", "TONE FREQ", "QMB LIST"]
        let toneTable = ["67.0", "69.3", "71.9", "74.4", "77.0", "79.7", "82.5", "85.4", "88.5", "91.5", "94.8", "97.4", "100.0", "103.5", "107.2", "110.9", "114.8", "118.8", "123.0", "127.3", "131.8", "136.5", "141.3", "146.2", "151.4", "156.7", "159.8", "162.2", "165.5", "167.9", "171.3", "173.8", "177.3", "179.9", "183.5", "186.2", "189.9", "192.8", "196.6", "199.5", "203.5", "206.5", "210.7", "218.1", "225.7", "229.1", "233.6", "241.8", "250.3", "254.1"]
        func valueText(_ label: String) -> String? {
            if label == "MEM CH" { return remote.activeMemoryChannel[rx].map { String(format: "CH %02d", $0 + 1) } ?? "—" }
            if label == "M-GROUP" { let group = remote.memoryGroupByReceiver[rx] ?? 0; return group == 0 ? "OFF" : "\(group)" }
            if label == "R. FIL" { return remote.rfFilters[rx].map { String($0) } }
            if label == "RPT" { return remote.functionSettings[label].map { ["SIMP", "+", "-"][$0] } }
            if label == "ENC/DEC" { return remote.functionSettings[label].map { ["OFF", "TSQ", "ENC"][$0] } }
            if label == "TONE FREQ" { return remote.functionTone[rx].flatMap { toneTable.indices.contains($0) ? toneTable[$0] : nil } }
            if label == "MIC EQ" { return remote.functionSettings[label].map { "\($0)%" } }
            return remote.functionSettings[label].map { "\(functionDisplayValue(label, $0))\(values[label] ?? "")" }
        }
        return VStack(spacing: 7) {
            HStack { Button("S. MENU") { funcMenu = nil; scopeMenu = rx }; Spacer(); Text("FUNCTION").font(.system(size: 13, weight: .black, design: .monospaced)); Spacer(); Button { funcMenu = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
                .padding(6).background(.black)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 7) {
                ForEach(labels, id: \.self) { label in
                    Button {
                        funcSelection[rx] = label
                        if label == "MEM CH" { remote.advanceMemoryChannel(rx: rx) }
                        if label == "M-GROUP" { remote.cycleMemoryGroup(rx: rx) }
                    } label: {
                        VStack(spacing: 3) {
                            Text(label).font(.system(size: 9, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                            Text(valueText(label) ?? "—").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(.red)
                        }.frame(maxWidth: .infinity).frame(height: 40).background(LinearGradient(colors: [Color(white: 0.37), Color(white: 0.10)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(0.25)))
                    }.buttonStyle(.plain).disabled(!adjustable.contains(label) || !remote.live)
                        .help(adjustable.contains(label) ? "Configurar no rádio por CAT" : "Requer suporte ao protocolo de memória do rádio")
                }
            }
            if let selected = funcSelection[rx], selected == "MEM CH" || selected == "M-GROUP" {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(selected == "MEM CH" ? "MEMORY CHANNEL" : "MEMORY GROUP")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                        Spacer()
                        if selected == "M-GROUP" {
                            Picker("Grupo", selection: Binding(get: { remote.memoryGroupByReceiver[rx] ?? 0 },
                                                               set: { remote.setMemoryGroup($0, rx: rx) })) {
                                Text("OFF").tag(0)
                                ForEach(1...5, id: \.self) { Text("GROUP \($0)").tag($0) }
                            }.frame(width: 130)
                        }
                        Text(remote.memoryStatus).font(.caption).foregroundStyle(.secondary)
                    }
                    if selected == "MEM CH" {
                        let entries = remote.channelsForMemoryGroup(rx: rx)
                        if entries.isEmpty {
                            Text(remote.memoryStatus == "Memória ainda não lida" ? "Aguardando leitura do rádio…" : "Nenhum canal válido neste grupo.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            ScrollView(.horizontal) {
                                HStack(spacing: 5) {
                                    ForEach(entries) { item in
                                        Button { remote.selectMemoryChannel(item, rx: rx) } label: {
                                            VStack(spacing: 2) {
                                                Text(item.tag.isEmpty ? String(format: "CH %02d", item.channel + 1) : item.tag)
                                                Text(String(format: "%02d  %@", item.channel + 1, item.frequency.formatted()))
                                                Text(modes.first(where: { Int($0.0, radix: 16) == item.mode })?.1 ?? "MODE")
                                            }.font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .padding(5).background(remote.activeMemoryChannel[rx] == item.channel ? .blue : Color(white: 0.17), in: RoundedRectangle(cornerRadius: 4))
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }.frame(height: 54)
                        }
                    }
                }.padding(7).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
            }
            if let selected = funcSelection[rx], ["RF POWER", "MONI LEVEL", "DNR LEVEL", "NB LEVEL", "VOX GAIN", "VOX DELAY", "ANTI VOX"].contains(selected) {
                let limits: [String: ClosedRange<Int>] = ["RF POWER": 5...200, "MONI LEVEL": 0...100, "DNR LEVEL": 0...15, "NB LEVEL": 0...10, "VOX GAIN": 0...100, "VOX DELAY": 0...33, "ANTI VOX": 0...100]
                let current = remote.functionSettings[selected] ?? limits[selected]!.lowerBound
                let upper = selected == "RF POWER" ? min(current, 200) : limits[selected]!.upperBound
                VStack(alignment: .leading, spacing: 4) {
                    HStack { Text(selected); Spacer(); Text(selected == "VOX DELAY" ? "\(functionDisplayValue(selected, current)) ms" : "\(current)\(values[selected] ?? "")").monospacedDigit().foregroundStyle(.red) }
                    Slider(value: Binding(get: { Double(current) }, set: { remote.setFunctionValue(selected, Int($0.rounded())) }), in: Double(limits[selected]!.lowerBound)...Double(max(limits[selected]!.lowerBound, upper)), step: 1)
                }.padding(7).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
            }
            if let selected = funcSelection[rx], selected == "MIC EQ" {
                let current = remote.functionSettings[selected] ?? 0
                VStack(alignment: .leading, spacing: 4) {
                    HStack { Text("MIC EQ"); Spacer(); Text("\(current)%").monospacedDigit().foregroundStyle(.red) }
                    Slider(value: Binding(get: { Double(current) }, set: { remote.setFunctionValue(selected, Int($0.rounded())) }), in: 0...100, step: 1)
                }.padding(7).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
            }
            if let selected = funcSelection[rx], selected == "RPT" {
                HStack { ForEach(Array(["SIMP", "+", "-"].enumerated()), id: \.offset) { index, title in
                    Button(title) { remote.setRepeaterShift(index, rx: rx) }.buttonStyle(.borderedProminent)
                        .tint(remote.functionSettings[selected] == index ? .blue : .gray)
                } }.padding(5)
            }
            if let selected = funcSelection[rx], selected == "ENC/DEC" {
                HStack { ForEach(Array(["OFF", "TSQ", "ENC"].enumerated()), id: \.offset) { index, title in
                    Button(title) { remote.setEncoderDecoder(index, rx: rx) }.buttonStyle(.borderedProminent)
                        .tint(remote.functionSettings[selected] == index ? .blue : .gray)
                } }.padding(5)
            }
            if let selected = funcSelection[rx], selected == "TONE FREQ" {
                let current = remote.functionTone[rx] ?? 0
                HStack {
                    Text("TONE FREQ"); Spacer()
                    Picker("Tom", selection: Binding(get: { current }, set: { remote.setToneFrequency($0, rx: rx) })) {
                        ForEach(toneTable.indices, id: \.self) { index in Text(toneTable[index]).tag(index) }
                    }.frame(width: 130)
                }.padding(5)
            }
            if let selected = funcSelection[rx], selected == "R. FIL" {
                HStack { Text("RF Filter"); Spacer(); Text("\(remote.rfFilters[rx] ?? 1)").monospacedDigit(); Button("Próximo") { remote.cycleRFFilter(rx: rx) } }
                    .padding(7).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
            }
            if let selected = funcSelection[rx], selected == "QMB LIST" {
                let entries = Array(loadQMBItems().prefix(qmbItemLimit))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("QMB LIST")
                        Picker("Posições", selection: $qmbItemLimit) {
                            Text("5 ch").tag(5)
                            Text("10 ch").tag(10)
                        }.frame(width: 105)
                        Spacer()
                        Button("Adicionar frequência atual") { addQMBItem(rx: rx) }
                            .disabled(!remote.live || remote.mainFrequency == nil)
                    }
                    if entries.isEmpty {
                        Text("Lista vazia — adicione a frequência atual.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(entries) { item in
                            HStack {
                                Text(String(format: "%llu", item.frequency)).monospacedDigit()
                                Text(item.mode).font(.caption.monospaced())
                                Spacer()
                                Button("Selecionar") {
                                    remote.tune(item.frequency, secondary: false)
                                    remote.changeMode(item.mode, rx: rx)
                                }.disabled(!remote.live)
                                Button(role: .destructive) { deleteQMBItem(item) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless)
                            }.font(.caption)
                        }
                    }
                }.padding(7).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
            }
        }.padding(6).frame(width: 710).background(Color(white: 0.73)).foregroundStyle(.white)
    }

    private func loadQMBItems() -> [QuickMemoryEntry] {
        guard let data = qmbItemsJSON.data(using: .utf8),
              let items = try? JSONDecoder().decode([QuickMemoryEntry].self, from: data) else { return [] }
        return Array(items.prefix(10))
    }

    private func saveQMBItems(_ items: [QuickMemoryEntry]) {
        guard let data = try? JSONEncoder().encode(Array(items.prefix(10))),
              let json = String(data: data, encoding: .utf8) else { return }
        qmbItemsJSON = json
    }

    private func addQMBItem(rx: Int) {
        guard let frequency = remote.mainFrequency else { return }
        var items = loadQMBItems()
        items.insert(QuickMemoryEntry(frequency: frequency, mode: remote.modesByReceiver[rx] ?? "1"), at: 0)
        saveQMBItems(items)
    }

    private func deleteQMBItem(_ item: QuickMemoryEntry) {
        saveQMBItems(loadQMBItems().filter { $0.id != item.id })
    }

    private func functionDisplayValue(_ key: String, _ value: Int) -> Int {
        guard key == "VOX DELAY" else { return value }
        if value <= 5 { return value == 0 ? 30 : value * 50 }
        let index = (value - 6) / 2 + 6
        return (index - 6) * 100 + 300
    }

    private func oscSamples(_ rx: Int) -> [Double] {
        guard let audio = remote.audioScope[rx], audio.count >= 200,
              audio.prefix(200).contains(where: { $0 != 255 }) else { return [] }
        return audio.prefix(200).map { Double(255 - Int($0)) / 255 }
    }

    private func fftSamples(_ rx: Int) -> [Double] {
        let input = oscSamples(rx)
        guard !input.isEmpty else { return [] }
        let dc = input.reduce(0, +) / Double(input.count)
        let windowed = input.enumerated().map { i, item in
            (item - dc) * (0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(input.count - 1)))
        }
        return (1...80).map { bin in
            let phase = 2 * Double.pi * Double(bin) / Double(input.count)
            var real = 0.0
            var imag = 0.0
            for (i, value) in windowed.enumerated() {
                real += value * cos(phase * Double(i))
                imag -= value * sin(phase * Double(i))
            }
            let magnitude = max(1e-6, hypot(real, imag) / Double(input.count))
            return min(1, max(0, (20 * log10(magnitude) + 90) / 75))
        }
    }

    private enum AudioPlotKind { case oscilloscope, fft }

    private func audioPlot(_ title: String, values: [Double], kind: AudioPlotKind,
                           detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                Text(detail).font(.caption2.monospacedDigit())
            }.padding(.horizontal, 5).foregroundStyle(instrumentAccent)
            ZStack {
                Canvas { context, size in
                    var grid = Path()
                    for index in 1..<6 {
                        let y = size.height * Double(index) / 6
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    for index in 1..<6 {
                        let x = size.width * Double(index) / 6
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    context.stroke(grid, with: .color(.white.opacity(0.12)))
                    guard values.count >= 2 else { return }
                    var trace = Path()
                    for (i, value) in values.enumerated() {
                        let x = size.width * Double(i) / Double(values.count - 1)
                        let y = kind == .oscilloscope
                            ? size.height * (0.5 - value * 0.45)
                            : size.height * (1 - value)
                        let p = CGPoint(x: x, y: y)
                        if i == 0 { trace.move(to: p) } else { trace.addLine(to: p) }
                    }
                    if kind == .fft {
                        var fill = trace
                        fill.addLine(to: CGPoint(x: size.width, y: size.height))
                        fill.addLine(to: CGPoint(x: 0, y: size.height))
                        fill.closeSubpath()
                        context.fill(fill, with: .color(Color.blue.opacity(0.72)))
                    }
                    context.stroke(trace, with: .color(kind == .oscilloscope ? instrumentAccent : .white), lineWidth: 1)
                }
                if values.isEmpty { Text("Sem amostras").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(height: 104)
            .background(scopeBackground)
            HStack {
                if kind == .fft {
                    ForEach(["0", "1.0", "2.0", "3.0", "4.0k"], id: \.self) { tick in
                        Text(tick).frame(maxWidth: .infinity)
                    }
                } else {
                    Text("Áudio recebido").frame(maxWidth: .infinity)
                }
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func receiverControls(_ secondary: Bool, frequency: UInt64?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            meterSelectionMenu(rx: secondary ? 1 : 0)
            HStack {
                Button {
                    remote.swapVFOs()
                } label: {
                    Text(secondary ? (remote.mainUsesVFOA ? "VFO B" : "VFO A")
                                   : (remote.mainUsesVFOA ? "VFO A" : "VFO B"))
                }
                .buttonStyle(.plain)
                .help("Trocar o VFO MAIN/SUB, como no botão de identificação do rádio original.")
                .disabled(!remote.live)
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                modePicker(rx: secondary ? 1 : 0)
            }
            frequencyDigits(frequency, secondary: secondary)
            HStack(spacing: 4) {
                Button(secondary ? "B → A" : "A → B") { remote.copyVFO(fromB: secondary) }
                    .disabled(!remote.live || remote.vfoA == nil || remote.vfoB == nil)
                Button("MAIN↔SUB") { remote.swapVFOs() }
                    .disabled(!remote.live)
                    .help("Trocar VFO MAIN/SUB (CAT SV; no executável original).")
                Button("QMB") { addQMBItem(rx: secondary ? 1 : 0) }
                    .disabled(!remote.live || frequency == nil)
                    .help("Guardar a frequência e modo atuais na lista QMB.")
                    .contextMenu {
                        let items = Array(loadQMBItems().prefix(qmbItemLimit))
                        Text("QMB · \(items.count)/\(qmbItemLimit)")
                        if items.isEmpty {
                            Text("Lista vazia")
                        } else {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                Button("\(index + 1). \(String(format: "%llu", item.frequency)) · \(item.mode)") {
                                    remote.tune(item.frequency, secondary: secondary)
                                    remote.changeMode(item.mode, rx: secondary ? 1 : 0)
                                }
                                .disabled(!remote.live)
                            }
                            Divider()
                            Button("Apagar lista QMB", role: .destructive) { saveQMBItems([]) }
                        }
                    }
                clarifierButton(rx: secondary ? 1 : 0)
                rfFilterPicker(rx: secondary ? 1 : 0)
            }
            HStack(spacing: 5) {
                receivePicker("ANT", command: "AN", rx: secondary ? 1 : 0, options: [(1,"1"), (2,"2"), (3,"3")])
                receivePicker("ATT", command: "RA", rx: secondary ? 1 : 0, options: [(0,"Off"), (1,"6"), (2,"12"), (3,"18")])
                receivePicker("IPO", command: "PA", rx: secondary ? 1 : 0, options: [(0,"IPO"), (1,"AMP1"), (2,"AMP2")])
                receivePicker("AGC", command: "GT", rx: secondary ? 1 : 0, options: [(0,"Off"), (4,"Fast"), (1,"Mid"), (2,"Slow"), (3,"Auto")])
            }.controlSize(.mini)
            HStack {
                filter("NB", command: "NB", rx: secondary ? 1 : 0)
                filter("DNR", command: "NR", rx: secondary ? 1 : 0)
                filter("DNF", command: "BC", rx: secondary ? 1 : 0)
                Spacer()
                filterButton("NOTCH", rx: secondary ? 1 : 0, type: 1)
                filterButton("CONT", rx: secondary ? 1 : 0, type: 0)
                filterButton("APF", rx: secondary ? 1 : 0, type: 2)
            }.controlSize(.mini)
            HStack {
                filterAdjustButton(rx: secondary ? 1 : 0, shift: true)
                filterAdjustButton(rx: secondary ? 1 : 0, shift: false)
                Spacer()
            }
            HStack {
                Button { remote.toggleReceiverAudioMute(secondary ? 1 : 0) } label: {
                    Image(systemName: remote.receiverAudioMuted[secondary ? 1 : 0] == true ? "speaker.slash.fill" : "speaker.fill")
                        .font(.system(size: 10)).foregroundStyle(instrumentAccent)
                }
                .buttonStyle(.plain)
                .help("Silenciar ou reativar o áudio deste receptor.")
                Slider(value: Binding(
                    get: { Double(remote.receiverAudioVolumes[secondary ? 1 : 0] ?? 50) },
                    set: { remote.setReceiverAudioVolume(Int($0.rounded()), rx: secondary ? 1 : 0) }
                ), in: 0...100, step: 1)
                    .accessibilityLabel("Volume de áudio \(secondary ? "SUB" : "MAIN")")
                Text(String(remote.receiverAudioVolumes[secondary ? 1 : 0] ?? 50))
                    .font(.caption.monospacedDigit()).frame(width: 26, alignment: .trailing)
            }.frame(height: 17)
            HStack {
                Text("RF").font(.system(size: 10, weight: .medium))
                Slider(value: Binding(get: { gainDraft ?? Double(remote.rfGains[secondary ? 1 : 0] ?? 0) },
                                      set: { gainDraft = $0 }), in: 0...255, step: 1) { editing in
                    if !editing, let gainDraft {
                        remote.setRFGain(Int(gainDraft), rx: secondary ? 1 : 0)
                        self.gainDraft = nil
                    }
                }.accessibilityLabel("Ganho RF de recepção")
                Text(remote.rfGains[secondary ? 1 : 0].map(String.init) ?? "—").font(.system(size: 10, design: .monospaced))
            }.disabled(!remote.live || remote.rfGains[secondary ? 1 : 0] == nil)
            filterResponse(rx: secondary ? 1 : 0)
            vctuneControls(rx: secondary ? 1 : 0)
            HStack {
                Spacer()
                Text(remote.transmitting ? "TX" : "RX")
                    .font(.caption.bold().monospaced()).foregroundStyle(remote.transmitting ? .red : .green)
                pttButton(rx: secondary ? 1 : 0)
            }
            let multiOn = secondary ? subMulti : mainMulti
            let multiLayout = secondary ? subMultiLayout : mainMultiLayout
            if multiOn && multiLayout == 2 {
                VStack(spacing: 3) {
                    audioPlot("OSCILLOSCOPE \(secondary ? "SUB" : "MAIN")",
                              values: oscSamples(secondary ? 1 : 0), kind: .oscilloscope,
                              detail: "10 ms/Div")
                    audioPlot("AF-FFT \(secondary ? "SUB" : "MAIN")",
                              values: fftSamples(secondary ? 1 : 0), kind: .fft,
                              detail: "ATT 10 dB")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).controlSize(.mini)
    }

    private func meterSelectionMenu(rx: Int) -> some View {
        let meterType = rx == 0 ? $mainMeterType : $subMeterType
        let analog = rx == 0 ? $mainMeterAnalog : $subMeterAnalog
        let selectedType = min(6, max(0, meterType.wrappedValue))
        let values = remote.meterValues[rx]
        let meterKey = meterKinds[selectedType]
        let sKey = rx == 0 ? "S_MAIN" : "S_SUB"
        let sValue = values[sKey] ?? 0
        let meterValue = values[meterKey] ?? 0
        let meterTicks = [
            ["0", "10", "50", "100", "150 W"], ["0", "25", "50", "75", "100"],
            ["1", "2", "3", "4", "5"], ["0", "10", "20", "30 dB"],
            ["0", "10", "20", "30 A"], ["0", "10", "20", "30 V"], ["50", "75", "100", "125", "150 °C"]
        ][selectedType]
        return Menu {
            Picker("Meter", selection: meterType) {
                ForEach(0..<7, id: \.self) { index in
                    Text("\(["A", "B", "C", "D", "E", "F", "G"][index]) · \(meterKinds[index])").tag(index)
                }
            }
            Toggle("Analog", isOn: analog)
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    Text("S").fontWeight(.bold)
                    ForEach(["1", "3", "5", "7", "9", "+20", "+40", "+60"], id: \.self) { tick in
                        Text(tick).frame(maxWidth: .infinity)
                    }
                }
                HStack(spacing: 6) {
                    Text(meterKinds[selectedType]).fontWeight(.bold)
                    ForEach(Array(meterTicks.enumerated()), id: \.offset) { _, tick in
                        Text(tick).frame(maxWidth: .infinity)
                    }
                    Text(analog.wrappedValue ? "ANA" : "BAR").fontWeight(.bold)
                }
                if analog.wrappedValue {
                    HStack(spacing: 6) {
                        Gauge(value: Double(sValue), in: 0...255) { Text("S") }
                            .gaugeStyle(.accessoryCircular).tint(instrumentAccent).frame(width: 27, height: 27)
                        Gauge(value: Double(meterValue), in: 0...255) { Text(meterKinds[selectedType]) }
                            .gaugeStyle(.accessoryCircular).tint(.orange).frame(width: 32, height: 27)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 5) {
                        Text("\(sValue)").frame(width: 18, alignment: .trailing)
                        ProgressView(value: Double(sValue), total: 255).tint(instrumentAccent)
                        Text("\(meterValue)").frame(width: 24, alignment: .trailing)
                        ProgressView(value: Double(meterValue), total: 255).tint(.orange)
                    }.frame(height: 3)
                }
            }
            .font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundStyle(.tertiary)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(scopeBackground, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .help("Seleção do medidor (A–G) e apresentação analógica, conforme o menu Meter do programa original.")
        .accessibilityLabel("Medidor do receptor \(rx == 0 ? "MAIN" : "SUB")")
    }

    private func frequencyDigits(_ frequency: UInt64?, secondary: Bool) -> some View {
        let hz = Int(clamping: frequency ?? 0)
        let digits = Array(String(format: "%06d", hz % 1_000_000))
        return HStack(spacing: 1) {
            Text(frequency == nil ? "—" : String(hz / 1_000_000))
                .contentShape(Rectangle())
                .overlay {
                    GeometryReader { geometry in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(SpatialTapGesture().onEnded { tap in
                                guard remote.live else { return }
                                // Original AFreqCtrl: upper half decrements,
                                // lower half increments.
                                let sign = tap.location.y <= geometry.size.height / 2 ? -1 : 1
                                remote.stepFrequency(receiver: secondary ? 1 : 0, direction: sign,
                                                     step: 1_000_000)
                            })
                    }
                }
                .overlay {
                    MouseWheelCatcher { event in
                        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 8 : event.deltaY
                        let steps = Int(delta.rounded(.towardZero))
                        if steps != 0 { remote.stepFrequency(receiver: secondary ? 1 : 0, direction: steps, step: 1_000_000) }
                    }
                }
            if frequency != nil {
                ForEach(digits.indices, id: \.self) { index in
                    if index == 0 || index == 3 { Text(".").foregroundStyle(.secondary) }
                    Text(String(digits[index]))
                        .overlay {
                            GeometryReader { geometry in
                                Rectangle().fill(.clear).contentShape(Rectangle())
                                    .gesture(SpatialTapGesture().onEnded { tap in
                                        guard remote.live else { return }
                                        // Match AFreqCtrl click direction from the original:
                                        // top half down, bottom half up.
                                        let sign = tap.location.y <= geometry.size.height / 2 ? -1 : 1
                                        remote.stepFrequency(receiver: secondary ? 1 : 0, direction: sign,
                                                             step: frequencyDigitSteps[index])
                                    })
                            }
                        }
                        .overlay {
                            MouseWheelCatcher { event in
                                let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 8 : event.deltaY
                                let steps = Int(delta.rounded(.towardZero))
                                guard steps != 0 else { return }
                                remote.stepFrequency(receiver: secondary ? 1 : 0, direction: steps,
                                                     step: frequencyDigitSteps[index])
                            }
                        }
                }
            }
        }
        .font(.system(size: 32, weight: .semibold, design: .monospaced))
        .foregroundStyle(frequency == nil ? Color.secondary : instrumentAccent)
        .help("Metade superior do dígito aumenta o passo. Metade inferior diminui.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(secondary ? "Frequência VFO B" : "Frequência VFO A")
        .accessibilityValue(frequency.map { "\($0) Hz" } ?? "Indisponível")
        .contextMenu { frequencyStepContextMenu }
    }

    @ViewBuilder
    private var frequencyStepContextMenu: some View {
        Picker("FAST step", selection: $fastFrequencyStep) {
            ForEach(fastFrequencySteps, id: \.0) { step, title in Text(title).tag(step) }
        }
        Picker("TUNING step", selection: $tuningFrequencyStep) {
            ForEach(tuningFrequencySteps, id: \.0) { step, title in Text(title).tag(step) }
        }
    }

    private func receivePicker(_ title: String, command: String, rx: Int, options: [(Int, String)]) -> some View {
        let value = remote.receiveOptions[command + String(rx)]
        return Menu {
            ForEach(options, id: \.0) { option in
                Button(option.1) { remote.setReceiveOption(command, value: option.0, rx: rx) }
            }
        } label: {
            Text(title + (value.flatMap { value in options.first { $0.0 == value }?.1 }.map { " " + $0 } ?? ""))
        }.fixedSize().disabled(!remote.live || value == nil)
    }

    private func rfFilterPicker(rx: Int) -> some View {
        let current = remote.rfFilters[rx]
        return Button(current.map { "R.FIL \($0)" } ?? "R.FIL") {
            remote.cycleRFFilter(rx: rx)
        }
        .contextMenu {
            ForEach([1, 3, 4, 5], id: \.self) { filter in
                Button("RF \(filter)" + (current == filter ? "  ✓" : "")) {
                    remote.setRFFilter(filter, rx: rx)
                }
            }
        }
        .buttonStyle(.bordered)
        .disabled(!remote.live)
        .help("Clique para avançar o filtro RF habilitado; clique secundário para selecionar RF 1, 3, 4 ou 5.")
    }

    private func filterButton(_ title: String, rx: Int, type: Int) -> some View {
        let active = remote.filterStates[rx * 10 + type] ?? false
        return Button(title) {
            if type == 1 { remote.toggleNotch(rx) }
            else { remote.toggleContAPF(rx, apf: type == 2) }
        }
        .buttonStyle(.bordered)
        .tint(active ? instrumentAccent : nil)
        .disabled(!remote.live)
    }

    private func toolButton(_ title: String) -> some View {
        let key = title == "MIC GAIN" ? "MIC PROC" : title
        let state = remote.toolStates[key]
        return Button(title) { remote.toggleTool(key) }
            .buttonStyle(.bordered)
            .tint(state.map { $0 > 0 } == true ? instrumentAccent : nil)
            .disabled(!remote.live || state == nil)
            .help(title == "TUNE" ? "Clique curto alterna o acoplador. A sintonia automática por pressão longa permanece indisponível durante estes testes." : "Estado sincronizado com o rádio via CAT.")
    }

    private func pendingControl(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .semibold, design: .monospaced))
            .lineLimit(1).fixedSize().foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            .help("Ainda não implementado; não envia comandos ao rádio.")
            .accessibilityLabel(title + " indisponível")
    }

    private func pttButton(rx: Int) -> some View {
        Text("PTT")
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(activePTTChannel == rx ? Color.red.opacity(0.5) : .white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color.red.opacity(0.8)) }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, pressing: { down in
                if down, activePTTChannel == nil {
                    activePTTChannel = rx
                    remote.setPTT(true)
                } else if !down, activePTTChannel == rx {
                    remote.setPTT(false)
                    activePTTChannel = nil
                }
            }, perform: {})
            .disabled(!remote.live)
            .help("Pressione e mantenha para transmitir; solte para retornar à recepção.")
    }

    private func filterAdjustButton(rx: Int, shift: Bool) -> some View {
        let mode = shift ? 1 : 2
        return Button(shift ? "SHIFT" : "WIDTH") {
            filterEditMode[rx] = filterEditMode[rx] == mode ? 0 : mode
        }
        .buttonStyle(.bordered)
        .tint(filterEditMode[rx] == mode ? instrumentAccent : nil)
        .disabled(!remote.live || (shift ? remote.filterShifts[rx] == nil : remote.filterWidths[rx] == nil))
        .help(shift ? "Ative e arraste o gráfico para ajustar SHIFT." : "Ative e arraste o gráfico para ajustar a largura do filtro.")
    }

    private func filterResponse(rx: Int) -> some View {
        let shift = remote.filterShifts[rx] ?? 0
        let widthIndex = remote.filterWidths[rx] ?? 18
        let isSSB = ["1", "2"].contains(remote.modesByReceiver[rx] ?? "1")
        let widthsHz = isSSB
            ? [300, 400, 600, 850, 1100, 1200, 1500, 1650, 1800, 1950, 2100, 2250, 2400, 2450,
               2500, 2600, 2700, 2800, 2900, 3000, 3200, 3500, 4000]
            : [50, 100, 150, 200, 250, 300, 350, 400, 450, 500, 600, 800, 1200, 1400, 1700,
               2000, 2400, 3000, 3200, 3500, 4000]
        let widthHz = widthsHz[min(max(widthIndex - 1, 0), widthsHz.count - 1)]
        return VStack(spacing: 1) {
            HStack {
                Text("SHIFT").foregroundStyle(.yellow)
                Spacer()
                Text("\(shift) Hz").foregroundStyle(.yellow)
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            GeometryReader { proxy in
                let size = proxy.size
                let center = size.width * (0.5 + CGFloat(shift) / 12_000)
                let half = max(5, size.width * CGFloat(widthHz) / 12_000)
                Canvas { context, canvasSize in
                    var base = Path()
                    base.move(to: CGPoint(x: 0, y: canvasSize.height - 5))
                    base.addLine(to: CGPoint(x: canvasSize.width, y: canvasSize.height - 5))
                    context.stroke(base, with: .color(.red.opacity(0.8)), lineWidth: 1)
                    var band = Path()
                    band.move(to: CGPoint(x: max(0, center - half), y: canvasSize.height - 5))
                    band.addLine(to: CGPoint(x: max(0, center - half * 0.75), y: 9))
                    band.addLine(to: CGPoint(x: min(canvasSize.width, center + half * 0.75), y: 9))
                    band.addLine(to: CGPoint(x: min(canvasSize.width, center + half), y: canvasSize.height - 5))
                    context.stroke(band, with: .color(.red), lineWidth: 2)
                    var fill = band
                    fill.addLine(to: CGPoint(x: max(0, center - half), y: canvasSize.height - 5))
                    context.fill(fill, with: .color(.gray.opacity(0.18)))
                    var marker = Path()
                    marker.move(to: CGPoint(x: center, y: 3))
                    marker.addLine(to: CGPoint(x: center, y: 12))
                    context.stroke(marker, with: .color(instrumentAccent), lineWidth: 1.5)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    guard remote.live else { return }
                    if filterEditMode[rx] == 1 {
                        let normalized = min(1, max(0, value.location.x / max(1, size.width)))
                        remote.setFilterShift(Int(((normalized - 0.5) * 2400).rounded()), rx: rx)
                    } else if filterEditMode[rx] == 2 {
                        let normalized = min(1, max(0, value.location.x / max(1, size.width)))
                        let maximum = isSSB ? 23.0 : 21.0
                        remote.setFilterWidth(1 + Int((normalized * (maximum - 1)).rounded()), rx: rx)
                    }
                })
            }
            .frame(height: 25)
            HStack {
                Spacer()
                Text("WIDTH  \(widthHz) Hz").foregroundStyle(.yellow)
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(Color.black.opacity(0.7))
        .overlay(alignment: .top) { Rectangle().fill(.red.opacity(0.8)).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private func vctuneControls(rx: Int) -> some View {
        HStack(spacing: 5) {
            Button("VC TUNE") { remote.toggleVCTune(rx) }
                .buttonStyle(.bordered)
                .tint(remote.vctEnabled[rx] == true ? instrumentAccent : nil)
                .disabled(!remote.live || remote.vctEnabled[rx] == nil)
            Button { remote.adjustVCTune(-1, rx: rx) } label: { Image(systemName: "minus") }
                .buttonStyle(.bordered).disabled(!remote.live || remote.vctEnabled[rx] != true)
            Slider(value: Binding(
                get: { Double(remote.vctValues[rx] ?? 88) },
                set: { remote.moveVCTuneSlider(to: Int($0.rounded()), rx: rx) }
            ), in: 0...176, step: 1)
                .tint(.red)
                .disabled(!remote.live || remote.vctEnabled[rx] != true || remote.vctValues[rx] == nil)
                .accessibilityLabel("Ajuste VC Tune \(rx == 0 ? "MAIN" : "SUB")")
            Button { remote.adjustVCTune(1, rx: rx) } label: { Image(systemName: "plus") }
                .buttonStyle(.bordered).disabled(!remote.live || remote.vctEnabled[rx] != true)
        }
        .controlSize(.small)
    }

    private func clarifierButton(rx: Int) -> some View {
        let active = (remote.clarifierRX[rx] ?? false) || (remote.clarifierTX[rx] ?? false)
        let offset = remote.clarifierOffsets[rx] ?? 0
        return Button("CLAR") { clarifierPopover = rx }
            .buttonStyle(.bordered).tint(active ? instrumentAccent : nil)
            .disabled(!remote.live || remote.clarifierOffsets[rx] == nil || remote.clarifierRX[rx] == nil)
            .popover(isPresented: Binding(get: { clarifierPopover == rx }, set: { if !$0 { clarifierPopover = nil } })) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("RX Clarifier", isOn: Binding(
                        get: { remote.clarifierRX[rx] ?? false },
                        set: { remote.setClarifier(rx: rx, receive: $0) }
                    ))
                    Toggle("TX Clarifier", isOn: Binding(
                        get: { remote.clarifierTX[rx] ?? false },
                        set: { remote.setClarifier(rx: rx, transmit: $0) }
                    ))
                    Text("Offset  •  \(offset) Hz").font(.headline)
                    Slider(value: Binding(
                        get: { Double(offset) },
                        set: { remote.setClarifier(rx: rx, offset: Int($0.rounded())) }
                    ), in: -9999...9999, step: 10)
                }.padding(16).frame(width: 280)
            }
    }

    private func modePicker(rx: Int) -> some View {
        Picker("Modo", selection: Binding(get: { remote.modesByReceiver[rx] ?? "" },
                                           set: { remote.changeMode($0, rx: rx) })) {
            Text("—").tag("")
            ForEach(modes, id: \.0) { mode in Text(mode.1).tag(mode.0) }
        }.fixedSize().disabled(!remote.live || remote.modesByReceiver[rx] == nil)
    }

    private var connectionSetup: some View {
        Form {
            Section("Rádio e conta") {
                Picker("Transceptor", selection: $model) {
                    ForEach(["FTDX10", "FTDX101", "FT-710"], id: \.self) { Text($0) }
                }
                TextField("Usuário", text: $user)
                SecureField("Senha", text: $password)
            }.disabled(remote.busy)
            Section("Rede") {
                TextField("Endereço IP", text: $host)
                TextField("Porta de controle", text: $port)
                TextField("Porta CAT", text: $catPort)
                TextField("Porta de áudio", text: $audioPort)
                TextField("Porta de espectro", text: $scopePort)
            }.disabled(remote.busy)
            Section {
                Picker("Qualidade", selection: $quality) {
                    ForEach(["PCM (16 kHz)", "PCM (8 kHz)", "µ-law (16 kHz)", "µ-law (8 kHz)"], id: \.self) { Text($0) }
                }
                bufferPicker("Buffer de envio", selection: $sendBuffer)
                bufferPicker("Buffer de recepção", selection: $receiveBuffer)
            } header: { Text("Perfil de áudio") }
            footer: { Text("O áudio de recepção usa a saída padrão do Mac.") }
            .disabled(remote.busy)
            Section {
                HStack {
                    Button("Conectar") {
                        sessionCredentials.host = host
                        sessionCredentials.user = user
                        sessionCredentials.password = password
                        remote.connect(host: host, port: port, user: user, password: password,
                                       catPort: catPort, model: model, scopePort: scopePort,
                                       audioPort: audioPort, audioQuality: quality,
                                       receiveBuffer: receiveBuffer, sendBuffer: sendBuffer)
                        if remote.busy {
                            password = ""
                            showingSetup = false
                        }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(remote.busy)
                    Button("Testar login") {
                        sessionCredentials.host = host
                        sessionCredentials.user = user
                        sessionCredentials.password = password
                        remote.connect(host: host, port: port, user: user, password: password)
                        if remote.busy { password = "" }
                    }.disabled(remote.busy)
                    if remote.busy { Button("Cancelar") { remote.disconnect() } }
                    else { Button("Fechar") { showingSetup = false; password = "" }.keyboardShortcut(.cancelAction) }
                }
                Text(remote.status).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 515, minHeight: 520)
        .onChange(of: host) { sessionCredentials.host = $0 }
        .onChange(of: user) { sessionCredentials.user = $0 }
    }

    private func filter(_ name: String, command: String, rx: Int) -> some View {
        let key = command + String(rx)
        return Toggle(name, isOn: Binding(get: { remote.receiveFlags[key] ?? false },
                                          set: { _ in remote.toggleReceive(command, rx: rx) }))
            .toggleStyle(.button).disabled(!remote.live || remote.receiveFlags[key] == nil)
    }

    private func bufferPicker(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Array(stride(from: 100, through: 1000, by: 100)), id: \.self) {
                Text("\($0) ms").tag($0)
            }
        }
    }
}

@main
struct RemoteApp: App {
    var body: some Scene {
        WindowGroup("SCU-LAN10 Remote") { RemoteView() }
            .commands {
                CommandGroup(replacing: .help) {
                    manual("Instalação (inglês)", file: "SCU-LAN10_Installation_Manual_ENG")
                    manual("Operação (inglês)", file: "SCU-LAN10_Operation_Manual_ENG")
                    Divider()
                    manual("Instalação (japonês)", file: "SCU-LAN10_Installation_Manual_JPN")
                    manual("Operação (japonês)", file: "SCU-LAN10_Operation_Manual_JPN")
                }
            }
        Window("SCU-LAN10 Settings", id: "settings") {
            EmbeddedSettingView(credentials: RemoteSessionCredentials.shared)
        }
    }

    private func manual(_ title: String, file: String) -> some View {
        Button(title) {
            if let url = Bundle.main.url(forResource: file, withExtension: "pdf") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}


private struct MouseWheelCatcher: NSViewRepresentable {
    let onWheel: (NSEvent) -> Void

    func makeNSView(context: Context) -> WheelCaptureNSView {
        let view = WheelCaptureNSView()
        view.onWheel = onWheel
        return view
    }

    func updateNSView(_ view: WheelCaptureNSView, context: Context) {
        view.onWheel = onWheel
    }

    final class WheelCaptureNSView: NSView {
        var onWheel: ((NSEvent) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .scrollWheel else { return nil }
            return self
        }

        override func scrollWheel(with event: NSEvent) {
            onWheel?(event)
        }
    }
}
