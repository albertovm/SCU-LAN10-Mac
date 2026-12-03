import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers

struct FirmwareFile {
    let version: String
    static let type = UTType(filenameExtension: "sfl") ?? .data

    init(url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "sfl" else { throw ValidationError.format }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 16_777_217),
              (577...16_777_216).contains(data.count) else { throw ValidationError.size }
        let lines = String(decoding: data.prefix(576), as: UTF8.self).components(separatedBy: "\n")
        guard lines.count > 8,
              let versionLine = lines.first(where: { $0.contains("[FIRM VERSION]") }),
              let colon = versionLine.firstIndex(of: ":") else { throw ValidationError.format }
        version = versionLine[versionLine.index(after: colon)...]
            .replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedText = lines[8].dropFirst(32).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty, let expected = UInt32(expectedText, radix: 16) else { throw ValidationError.format }
        let table: [UInt32] = (0..<256).map { entry in
            (0..<8).reduce(UInt32(entry)) { crc, _ in
                (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320)
            }
        }
        func update(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
            (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xff)]
        }
        let bodyCRC = data.dropFirst(576).reduce(UInt32.max, update)
        let suffix: [UInt8] = [0x61, 0xb7, 0x38, 0x9d]
        guard (suffix.reduce(bodyCRC, update) ^ UInt32.max) == expected else { throw ValidationError.checksum }
    }

    enum ValidationError: LocalizedError {
        case format, size, checksum
        var errorDescription: String? {
            switch self {
            case .format: return "O cabeçalho do arquivo SFL não tem o formato esperado."
            case .size: return "O tamanho do arquivo está fora do intervalo esperado."
            case .checksum: return "O CRC do arquivo não confere."
            }
        }
    }
}

enum SettingPage: String, CaseIterable, Identifiable {
    case network = "Rede", account = "Conta", firmware = "Firmware"
    var id: Self { self }
    var queries: [String] {
        switch self {
        case .network: return ["getaddr", "getmac", "getrmtport"]
        case .account: return ["users"]
        case .firmware: return ["version"]
        }
    }
    func label(for command: String) -> String {
        switch command {
        case "getaddr": return "IP, máscara e gateway"
        case "getmac": return "Endereço MAC"
        case "getrmtport": return "Porta de controle PCC"
        case "users": return "Contas cadastradas"
        default: return "Versão do firmware"
        }
    }
}

final class EmbeddedVersionQuery: ObservableObject {
    @Published private(set) var status = "Informe o endereço do SCU-LAN10 na rede local." {
        didSet { recordStatus() }
    }
    @Published private(set) var response = ""
    @Published private(set) var running = false
    private(set) var mutationConfirmed = false
    @Published private(set) var authenticated = false
    @Published private(set) var values: [String: String] = [:]
    private enum Step { case login, password, prompt, query }
    private var page = SettingPage.firmware
    private var pending: [String] = []
    private var current = ""
    private var incomplete = false
    private var writing = false
    private var connection: NWConnection?
    private var step = Step.login
    private var buffer = Data()
    private var user = ""
    private var password = ""
    private var negotiation = 0
    private var optionCommand: UInt8 = 0

    private func recordStatus() {
        let directory = Bundle.main.bundleURL.deletingLastPathComponent()
        let log = directory.appendingPathComponent("setting-connection.log")
        let entry = Data("\(ISO8601DateFormatter().string(from: Date())) \(status)\n".utf8)
        do {
            if FileManager.default.fileExists(atPath: log.path) {
                let handle = try FileHandle(forWritingTo: log)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: entry)
            } else {
                try entry.write(to: log, options: .atomic)
            }
        } catch {
            NSLog("Falha ao gravar o diagnóstico de conexão.")
        }
    }

    func start(host: String, user: String, password: String, page: SettingPage, commands: [String]? = nil,
               writing: Bool = false) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !user.isEmpty,
              !user.contains(where: { $0.isNewline }), !password.contains(where: { $0.isNewline }) else {
            status = "Confira o endereço e as credenciais."
            return
        }
        self.user = user
        self.password = password
        self.page = page
        pending = commands ?? page.queries
        self.writing = writing
        mutationConfirmed = false
        if !writing {
            for command in pending { values.removeValue(forKey: command) }
        }
        incomplete = false
        buffer.removeAll()
        negotiation = 0
        response = ""
        step = .login
        running = true
        status = "Conectando à porta TCP 2023…"
        let channel = NWConnection(host: NWEndpoint.Host(host), port: 2023, using: .tcp)
        connection = channel
        channel.stateUpdateHandler = { [weak self, weak channel] state in
            guard let self, let channel, self.connection === channel else { return }
            switch state {
            case .ready:
                self.status = "Aguardando o pedido de login…"
                self.receive(channel)
            case .failed(let error): self.finish("Falha na conexão: \(error.localizedDescription)")
            default: break
            }
        }
        channel.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak channel] in
            guard let self, let channel, self.connection === channel else { return }
            self.finish("Tempo esgotado. Último estado: \(self.status)")
        }
    }

    func finish(_ message: String) {
        connection?.cancel()
        connection = nil
        user = ""
        password = ""
        pending.removeAll()
        current = ""
        buffer.removeAll()
        running = false
        status = message
    }

    func signOut() {
        finish("Informe o endereço do SCU-LAN10 na rede local.")
        authenticated = false
        values.removeAll()
        response = ""
    }

    private func receive(_ channel: NWConnection) {
        channel.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, ended, error in
            guard let self, self.connection === channel else { return }
            if let data { self.consume(data, channel: channel) }
            guard self.connection === channel else { return }
            if let error { self.finish(error.localizedDescription) }
            else if ended { self.finish("O equipamento encerrou a conexão.") }
            else { self.receive(channel) }
        }
    }

    private func consume(_ data: Data, channel: NWConnection) {
        var replies = Data()
        for byte in data {
            switch negotiation {
            case 1:
                if (251...254).contains(byte) { optionCommand = byte; negotiation = 2 }
                else if byte == 250 { negotiation = 3 }
                else { negotiation = 0 }
            case 2:
                if optionCommand == 251 { replies.append(contentsOf: [255, 254, byte]) }
                if optionCommand == 253 { replies.append(contentsOf: [255, 252, byte]) }
                negotiation = 0
            case 3: if byte == 255 { negotiation = 4 }
            case 4: negotiation = byte == 240 ? 0 : 3
            default:
                if byte == 255 { negotiation = 1 }
                else { buffer.append(byte) }
            }
        }
        if !replies.isEmpty { send(replies, channel: channel) }
        guard buffer.count <= 32768 else { finish("Resposta maior que a esperada."); return }
        let text = String(decoding: buffer, as: UTF8.self)
        switch step {
        case .login where text.localizedCaseInsensitiveContains("login:"):
            advance(.password, line: user, status: "Aguardando pedido de senha…", channel: channel)
        case .password where text.localizedCaseInsensitiveContains("password:"):
            advance(.prompt, line: password, status: "Aguardando autenticação…", channel: channel)
            password = ""
        case .prompt where text.localizedCaseInsensitiveContains("Login incorrect")
            || text.localizedCaseInsensitiveContains("login:"):
            finish("O equipamento recusou as credenciais.")
        case .prompt where text.contains("LAN-UNIT>"):
            authenticated = true
            nextQuery(channel)
        case .query:
            if writing, current == "reboot", text.contains("restart......") {
                finish("O equipamento confirmou o reinício.")
                return
            }
            if let prompt = text.range(of: "LAN-UNIT>") {
                let value = text[..<prompt.lowerBound].split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && $0 != current }.joined(separator: "\n")
                if writing {
                    let tokens = value.split(whereSeparator: \.isWhitespace)
                    mutationConfirmed = tokens.contains("OK") && !tokens.contains("ERR")
                    finish(mutationConfirmed
                           ? "Alteração aceita pelo equipamento. Leia novamente para conferir."
                           : "O equipamento não confirmou a alteração. Leia novamente para conferir.")
                    return
                }
                if value.isEmpty || value.hasPrefix("ERR") { incomplete = true }
                values[current] = value
                if !response.isEmpty { response += "\n\n" }
                response += page.label(for: current) + "\n" + (value.isEmpty ? "Sem dados na resposta." : value)
                nextQuery(channel)
            }
        default: break
        }
    }

    private func nextQuery(_ channel: NWConnection) {
        guard !pending.isEmpty else {
            finish(incomplete ? "Leitura concluída com respostas incompletas." : "Leitura concluída.")
            return
        }
        current = pending.removeFirst()
        advance(.query, line: current,
                status: writing ? "Aguardando confirmação do equipamento…" : "Consultando \(page.label(for: current).lowercased())…",
                channel: channel)
    }

    private func advance(_ next: Step, line: String, status: String, channel: NWConnection) {
        buffer.removeAll()
        step = next
        self.status = status
        send(Data((line + "\n").utf8), channel: channel)
    }

    private func send(_ data: Data, channel: NWConnection) {
        channel.send(content: data, completion: .contentProcessed { [weak self, weak channel] error in
            guard let self, let channel, self.connection === channel, let error else { return }
            self.finish(error.localizedDescription)
        })
    }
}

struct EmbeddedSettingView: View {
    @ObservedObject private var credentials: RemoteSessionCredentials
    @StateObject private var query = EmbeddedVersionQuery()
    @State private var host: String
    @State private var user: String
    @State private var password: String
    @State private var page: SettingPage? = .network
    @State private var signedIn = false
    @State private var revealPassword = false
    @State private var ip = ""
    @State private var mask = ""
    @State private var gateway = ""
    @State private var pcc = ""
    @State private var selectedAccount = ""
    @State private var accountName = ""
    @State private var accountPassword = ""
    @State private var repeatedAccountPassword = ""
    @State private var replacementLoginPassword: String?
    @State private var accountAction: AccountAction?
    @State private var confirming = false
    @State private var pendingCommand = ""
    @State private var confirmTitle = ""
    @State private var confirmMessage = ""
    @State private var choosingFirmware = false
    @State private var firmwareName = ""
    @State private var firmwareVersion = ""
    @State private var firmwareError = ""

    init(credentials: RemoteSessionCredentials) {
        _credentials = ObservedObject(wrappedValue: credentials)
        _host = State(initialValue: credentials.host)
        _user = State(initialValue: credentials.user)
        _password = State(initialValue: credentials.password)
    }

    private enum AccountAction: String, Identifiable {
        case add = "Adicionar usuário", password = "Alterar senha"
        var id: Self { self }
    }

    var body: some View {
        Group {
            if signedIn { settings } else { login }
        }
        .onChange(of: query.authenticated) { authenticated in
            if authenticated { signedIn = true }
        }
        .onChange(of: page) { selection in
            guard signedIn, !query.running, let selection else { return }
            read(selection)
        }
        .onAppear {
            if !signedIn {
                host = credentials.host
                user = credentials.user
                password = credentials.password
            }
        }
    }

    private var login: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("SCU-LAN10", systemImage: "network").font(.largeTitle)
            Form {
                TextField("Endereço IP", text: $host)
                TextField("Usuário", text: $user)
                HStack {
                    if revealPassword { TextField("Senha", text: $password) }
                    else { SecureField("Senha", text: $password) }
                    Button {
                        revealPassword.toggle()
                    } label: {
                        Image(systemName: revealPassword ? "eye.slash" : "eye")
                    }
                    .accessibilityLabel(revealPassword ? "Ocultar senha" : "Mostrar senha")
                }
            }.formStyle(.grouped).disabled(query.running)
            HStack {
                Text(query.status).foregroundStyle(.secondary)
                Spacer()
                if query.running { Button("Cancelar") { query.finish("Conexão cancelada.") } }
                Button("Entrar") {
                    read(.firmware, SettingPage.firmware.queries + SettingPage.network.queries + SettingPage.account.queries)
                }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(query.running)
            }
        }.padding(24).frame(minWidth: 490, idealWidth: 520, minHeight: 310, idealHeight: 340)
    }

    private var settings: some View {
        NavigationSplitView {
            List(selection: $page) {
                Label("Rede", systemImage: "network").tag(SettingPage.network)
                Label("Conta", systemImage: "person.crop.circle").tag(SettingPage.account)
                Label("Firmware", systemImage: "cpu").tag(SettingPage.firmware)
            }.navigationSplitViewColumnWidth(min: 145, ideal: 175)
        } detail: {
            Form {
                switch page ?? .network {
                case .network:
                    Section("Ethernet") {
                        TextField("Endereço IP", text: $ip)
                        TextField("Máscara de sub-rede", text: $mask)
                        TextField("Gateway padrão", text: $gateway)
                        row("Endereço MAC", query.values["getmac"])
                        HStack {
                            Button("Ler Ethernet") { read(.network, ["getaddr", "getmac"]) }
                            Button("Aplicar") {
                                let route = gateway.isEmpty ? "0.0.0.0" : gateway
                                confirm("setaddr \(ip) \(mask) \(route)", title: "Aplicar configuração Ethernet?",
                                        message: "A conexão pode cair. Se mudar o IP, entre novamente pelo novo endereço.")
                            }.disabled(!validIPv4(ip) || !validMask(mask) || (!gateway.isEmpty && !validIPv4(gateway)))
                        }.disabled(query.running)
                    }
                    Section("Configuração PCC") {
                        TextField("Porta de controle", text: $pcc)
                        HStack {
                            Button("Ler porta") { read(.network, ["getrmtport"]) }
                            Button("Aplicar") {
                                if let port = UInt16(pcc) {
                                    confirm("setrmtport \(port)", title: "Alterar porta de controle?",
                                            message: "Os clientes de controle remoto precisarão usar a porta \(port).")
                                }
                            }.disabled((UInt16(pcc) ?? 0) == 0)
                        }.disabled(query.running)
                    }
                case .account:
                    Section("Usuários") {
                        HStack {
                            Button("Ler") { read(.account) }
                            Button("Adicionar") { editAccount(.add) }
                            Button("Remover") {
                                confirm("deluser \(selectedAccount)", title: "Remover \(selectedAccount)?",
                                        message: selectedAccount.caseInsensitiveCompare(user) == .orderedSame
                                            ? "Esta é a conta em uso. Se removê-la, você precisará de outra conta para entrar."
                                            : "O usuário perderá o acesso ao SCU-LAN10.")
                            }.disabled(!hasSelectedAccount)
                            Button("Alterar senha") { editAccount(.password) }.disabled(!hasSelectedAccount)
                        }.disabled(query.running)
                    }
                    Section("Contas cadastradas") {
                        if accounts.isEmpty {
                            Text(query.values["users"] == nil ? "Clique em Ler para buscar as contas." : "Nenhuma conta disponível.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(accounts.prefix(10)), id: \.self) { name in
                            Button {
                                selectedAccount = name
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                                    Text(name).fontWeight(selectedAccount == name ? .semibold : .regular)
                                    Spacer()
                                    if selectedAccount == name {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                            .accessibilityLabel("Selecionada")
                                    }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(query.running)
                        }
                        if accounts.count > 10 {
                            Text("Mostrando 10 de \(accounts.count) contas.").foregroundStyle(.secondary)
                        }
                    }
                case .firmware:
                    Section("Informações do equipamento") {
                        row("Versão", query.values["version"])
                        Button("Consultar versão") { read(.firmware) }.disabled(query.running)
                    }
                    Section("Atualização de firmware") {
                        row("Arquivo", firmwareName)
                        row("Versão do arquivo", firmwareVersion)
                        Button("Escolher arquivo…") { choosingFirmware = true }.disabled(query.running)
                        if !firmwareError.isEmpty {
                            Text(firmwareError).foregroundStyle(.red)
                        } else if !firmwareVersion.isEmpty {
                            Text("Cabeçalho e CRC conferidos. Transferência ainda indisponível.")
                                .foregroundStyle(.secondary)
                        }
                        Button("Reiniciar SCU-LAN10") {
                            confirm("reboot", title: "Reiniciar SCU-LAN10?",
                                    message: "O equipamento ficará indisponível durante o reinício.")
                        }.disabled(query.running)
                    }
                }
                Section {
                    HStack {
                        if query.running { ProgressView().controlSize(.small) }
                        Text(query.status).foregroundStyle(.secondary)
                        Spacer()
                        if query.running { Button("Cancelar") { query.finish("Conexão cancelada.") } }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle((page ?? .network).rawValue)
            .toolbar {
                Button {
                    query.signOut()
                    password = ""
                    revealPassword = false
                    signedIn = false
                } label: {
                    Label("Sair", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }.frame(minWidth: 660, minHeight: 410)
        .onChange(of: query.values) { values in
            let addresses = (values["getaddr"] ?? "").split(whereSeparator: \.isWhitespace)
                .map(String.init).filter(validIPv4)
            if addresses.count >= 2 {
                ip = addresses[0]
                mask = addresses[1]
                gateway = addresses.dropFirst(2).first ?? ""
            }
            if let port = values["getrmtport"]?.split(whereSeparator: \.isWhitespace).first, UInt16(port) != nil {
                pcc = String(port)
            }
        }
        .onChange(of: query.values["getaddr"]) { value in
            let addresses = (value ?? "").split(whereSeparator: \.isWhitespace)
                .map(String.init).filter(validIPv4)
            if addresses.count >= 2 {
                ip = addresses[0]
                mask = addresses[1]
                gateway = addresses.dropFirst(2).first ?? ""
            }
        }
        .onChange(of: query.values["getrmtport"]) { value in
            if let port = value?.split(whereSeparator: \.isWhitespace).first(where: { UInt16($0) != nil }) {
                pcc = String(port)
            }
        }
        .onChange(of: query.running) { running in
            if !running, let replacementLoginPassword {
                if query.mutationConfirmed { password = replacementLoginPassword }
                self.replacementLoginPassword = nil
            }
            if !running && !accounts.prefix(10).contains(selectedAccount) {
                selectedAccount = ""
            }
        }
        .alert(confirmTitle, isPresented: $confirming) {
            Button("Cancelar", role: .cancel) { pendingCommand = "" }
            Button("Confirmar", role: .destructive) {
                let command = pendingCommand
                pendingCommand = ""
                query.start(host: host, user: user, password: password, page: page ?? .network,
                            commands: [command], writing: true)
            }
        } message: { Text(confirmMessage) }
        .sheet(item: $accountAction, onDismiss: {
            accountPassword = ""
            repeatedAccountPassword = ""
        }) { action in
            VStack(alignment: .leading, spacing: 15) {
                Text(action.rawValue).font(.headline)
                TextField("Usuário", text: $accountName).disabled(action == .password)
                SecureField("Nova senha", text: $accountPassword)
                SecureField("Repetir senha", text: $repeatedAccountPassword)
                if !repeatedAccountPassword.isEmpty && repeatedAccountPassword != accountPassword {
                    Text("As senhas não coincidem.").foregroundStyle(.red)
                }
                HStack {
                    Button("Cancelar") { accountAction = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Aplicar") {
                        let verb = action == .add ? "adduser" : "upasswd"
                        query.start(host: host, user: user, password: password, page: .account,
                                    commands: ["\(verb) \(accountName) \(accountPassword)"], writing: true)
                        if action == .password && query.running && accountName.caseInsensitiveCompare(user) == .orderedSame {
                            replacementLoginPassword = accountPassword
                        }
                        accountAction = nil
                    }.keyboardShortcut(.defaultAction)
                        .disabled(!validToken(accountName) || !validToken(accountPassword)
                                  || repeatedAccountPassword != accountPassword)
                }
            }.padding(24).frame(width: 380)
        }
        .fileImporter(isPresented: $choosingFirmware, allowedContentTypes: [FirmwareFile.type]) { result in
            firmwareName = ""
            firmwareVersion = ""
            firmwareError = ""
            do {
                let url = try result.get()
                firmwareName = url.lastPathComponent
                firmwareVersion = try FirmwareFile(url: url).version
            } catch {
                firmwareError = error.localizedDescription
            }
        }
    }

    private var accounts: [String] {
        let names = (query.values["users"] ?? "").split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first else { return nil }
            if first.uppercased() == "NO" || first.uppercased() == "USER" || first.uppercased() == "ERR" { return nil }
            if parts.count == 1 { return String(first) }
            return Int(first) == nil ? nil : String(parts[1])
        }
        return Array(Set(names)).sorted()
    }

    private var hasSelectedAccount: Bool {
        validToken(selectedAccount) && accounts.prefix(10).contains(selectedAccount)
    }

    private func editAccount(_ action: AccountAction) {
        accountName = action == .add ? "" : selectedAccount
        accountPassword = ""
        repeatedAccountPassword = ""
        accountAction = action
    }

    private func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func validIPv4(_ value: String) -> Bool {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4 && components.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && UInt8($0) != nil
        }
    }

    private func validMask(_ value: String) -> Bool {
        guard validIPv4(value) else { return false }
        let bits = value.split(separator: ".").compactMap { UInt32($0) }.reduce(0) { ($0 << 8) | $1 }
        let inverse = ~bits
        return bits != 0 && (inverse & (inverse &+ 1)) == 0
    }

    private func confirm(_ command: String, title: String, message: String) {
        pendingCommand = command
        confirmTitle = title
        confirmMessage = message
        confirming = true
    }

    private func read(_ section: SettingPage, _ commands: [String]? = nil) {
        query.start(host: host, user: user, password: password, page: section, commands: commands)
    }

    private func row(_ label: String, _ value: String?) -> some View {
        LabeledContent(label) {
            Text(value.flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                .textSelection(.enabled)
        }
    }
}

