// Renovador.swift — o fluxo da renovação, igual ao do SideStore:
//   SignInOperation (login GSA + 2FA) -> FetchProvisioningProfilesOperation (app ID + perfil novo no portal)
//   -> RefreshAppOperation (instala o perfil pelo misagent, SEM reinstalar o app).
// Referência: SideStore/SideStore/Core/{Auth,Anisette,Operations,DeviceApi}. Parte do plugin AgendaRenovacao (AGPL-3.0).
import Foundation
import SideSign
import AnisetteKit

final class Renovador: @unchecked Sendable {
    static let shared = Renovador()

    let portal = DeveloperPortal.shared
    private let xcodeVersion = "26.0 (26A242)"   // o mesmo padrão do SideStore (AnisetteConfigManager)
    private let listaServidores = URL(string: "https://servers.sidestore.io/servers.json")!
    // 29/11/2026: a Apple (gsa.apple.com) responde 503 a qualquer login cujo X-Mme-Client-Info tenha
    // "com.apple.dt.Xcode" (desde set/2026) ou "macOS;" (desde 20/11/2026). Os servidores públicos ainda mandam o
    // cabeçalho do Xcode e o padrão do AnisetteKit usa "macOS;". Valores que funcionam (SideStore, issues #1741/#1745):
    private let clientInfoOK = "<MacBookPro13,3> <Mac OS X;27.2;26B118> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    private let userAgentOK = "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
    private let kCabecalho = "agendaRenovacao.cabecalhoAkd"   // versão do conserto; troca = refaz o registro do aparelho
    // Servidores de anisette de Mac primeiro: a Apple recusa os baseados em Android.
    private let servidoresMac = ["https://new.ani.sidestore.io", "https://mac-ani.jkcoxson.com"]
    private let servidoresReserva = ["https://ani.sidestore.io", "https://ani.sidestore.app",
                                     "https://ani.sidestore.zip", "https://ani.846969.xyz"]
    let d = UserDefaults.standard
    private let kValidade = "agendaRenovacao.validade"
    private let kUltima = "agendaRenovacao.ultimaRenovacao"
    private let kErro = "agendaRenovacao.ultimoErro"
    private let kAnisette = "agendaRenovacao.ultimoAnisette"
    private let kPortaRP = "agendaRenovacao.portaRemotePairing"   // última porta do RemotePairing que respondeu

    // 2FA: o pedido de código vai para o JS (evento) e a resposta volta por enviarCodigo().
    private let trava = NSLock()
    private var pedidoCodigo: CheckedContinuation<TwoFactorResponse, Error>?
    private var telefoneSMS: String?
    private var ocupado = false
    var aoPedirCodigo: (([String: Any]) -> Void)?
    // Atualização do app (Atualizador.swift): progresso para o JS e aviso de que a instalação vai começar.
    var aoProgredir: (([String: Any]) -> Void)?
    var aoInstalar: (() -> Void)?
    var ultimoProgresso: (String, Int) = ("", -1)

    // MARK: pareamento

    var arquivoPareamento: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("agenda-pairing.plist")
    }

    func salvarPareamento(_ dados: Data) throws -> [String: Any] {
        let tipo = try Aparelho.tipo(de: dados)
        try dados.write(to: arquivoPareamento, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = arquivoPareamento
        var valores = URLResourceValues()
        valores.isExcludedFromBackup = true
        try? url.setResourceValues(valores)
        var r: [String: Any] = ["tipo": tipo.rawValue]
        if let udid = Aparelho.lerPlist(dados)?["UDID"] as? String { r["udid"] = udid }
        return r
    }

    func apagarPareamento() { try? FileManager.default.removeItem(at: arquivoPareamento) }

    /// Pareamento embutido no pacote do app (o PC coloca "agenda-pairing.plist" dentro do .app antes de
    /// assinar e instalar; o arquivo nunca vai para o GitHub). Vale quando não há um escolhido pelo usuário.
    var pareamentoEmbutido: URL? { Bundle.main.url(forResource: "agenda-pairing", withExtension: "plist") }

    func lerPareamento() -> Data? {
        if let d = try? Data(contentsOf: arquivoPareamento) { return d }
        if let u = pareamentoEmbutido { return try? Data(contentsOf: u) }
        return nil
    }

    // MARK: perfil embutido (o que o AltStore colocou no app)

    struct PerfilLocal {
        let teamID: String?
        let validade: Date?
        let certificados: [Data]
    }

    func perfilEmbutido() -> PerfilLocal? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let dados = try? Data(contentsOf: url) else { return nil }
        return perfilLocal(dados)
    }

    private func perfilLocal(_ dados: Data) -> PerfilLocal? {
        guard let p = try? ProvisioningProfile(data: dados) else { return nil }
        return PerfilLocal(teamID: p.teamIdentifier, validade: p.expirationDate, certificados: certificados(dados))
    }

    /// DeveloperCertificates do plist dentro do .mobileprovision (para ver se o certificado do AltStore continua no perfil novo).
    private func certificados(_ dados: Data) -> [Data] {
        let texto = String(decoding: dados, as: UTF8.self)
        guard let i = texto.range(of: "<?xml"), let f = texto.range(of: "</plist>", range: i.lowerBound..<texto.endIndex),
              let plist = Aparelho.lerPlist(Data(texto[i.lowerBound..<f.upperBound].utf8)) else { return [] }
        return plist["DeveloperCertificates"] as? [Data] ?? []
    }

    // MARK: VPN e porta do RemotePairing

    struct Caminho {
        let tunel: Bool          // o LocalDevVPN entrega conexões ao iPhone (algum serviço respondeu)
        let porta: UInt16?       // porta que respondeu (RemotePairing, ou 62078 no pareamento lockdown)
        let testadas: [UInt16]
    }

    /// Testa a VPN como o SideStore (minimuxer DeviceConnectionManager.tcpProbe + resolveServicePort):
    /// lockdown -> 62078; RemotePairing -> a porta pedida, a última que funcionou e a 49152, em paralelo e junto
    /// com o 62078 (que diz se o túnel está de pé). Com o túnel de pé e o RemotePairing calado, descobre a porta
    /// pelo Bonjour e guarda. Antes (1.0.19) só a 49152 era testada: porta diferente = "VPN sem resposta".
    func caminho(ip: String, portaRP: UInt16, tipo: TipoPareamento?) async -> Caminho {
        guard tipo == .rppairing else {
            let ok = await Aparelho.vpnResponde(ip: ip, porta: PortaRP.lockdown)
            return Caminho(tunel: ok, porta: ok ? PortaRP.lockdown : nil, testadas: [PortaRP.lockdown])
        }
        let candidatas = PortaRP.candidatas(pedida: portaRP, ultimaQueFuncionou: d.integer(forKey: kPortaRP))
        let respostas = await withTaskGroup(of: (UInt16, Bool).self, returning: [UInt16: Bool].self) { grupo in
            for p in candidatas + [PortaRP.lockdown] {
                grupo.addTask { (p, await Aparelho.vpnResponde(ip: ip, porta: p)) }
            }
            var r: [UInt16: Bool] = [:]
            for await (p, ok) in grupo { r[p] = ok }
            return r
        }
        if let p = candidatas.first(where: { respostas[$0] == true }) {
            d.set(Int(p), forKey: kPortaRP)
            return Caminho(tunel: true, porta: p, testadas: candidatas)
        }
        guard respostas[PortaRP.lockdown] == true else {
            return Caminho(tunel: false, porta: nil, testadas: candidatas)
        }
        if let p = await Aparelho.descobrirPortaRP(), !candidatas.contains(p),
           await Aparelho.vpnResponde(ip: ip, porta: p) {
            d.set(Int(p), forKey: kPortaRP)
            return Caminho(tunel: true, porta: p, testadas: candidatas + [p])
        }
        return Caminho(tunel: true, porta: nil, testadas: candidatas)
    }

    // MARK: estado

    func estado(ip: String, portaRP: UInt16, lerAparelho: Bool) async -> [String: Any] {
        let bid = Bundle.main.bundleIdentifier ?? ""
        let emb = perfilEmbutido()
        let renovada = d.object(forKey: kValidade) as? Date
        var validade = emb?.validade
        if let renovada, renovada > (validade ?? .distantPast) { validade = renovada }

        var r: [String: Any] = [
            "bundleId": bid,
            "logado": Cofre.ler(.token) != nil || Cofre.ler(.senha) != nil,
            "temPareamento": FileManager.default.fileExists(atPath: arquivoPareamento.path) || pareamentoEmbutido != nil,
            "pareamentoEmbutido": !FileManager.default.fileExists(atPath: arquivoPareamento.path) && pareamentoEmbutido != nil
        ]
        if let id = Cofre.ler(.appleID) { r["appleId"] = mascarar(id) }
        if let t = emb?.teamID { r["teamId"] = t }
        if let v = emb?.validade { r["validadeEmbutida"] = iso(v) }
        if let renovada { r["validadeRenovada"] = iso(renovada) }
        if let u = d.object(forKey: kUltima) as? Date { r["ultimaRenovacao"] = iso(u) }
        if let e = d.string(forKey: kErro) { r["ultimoErro"] = e }

        var tipo: TipoPareamento? = nil
        if let p = lerPareamento() {
            tipo = try? Aparelho.tipo(de: p)
            r["tipoPareamento"] = tipo?.rawValue ?? "inválido"
        }
        let cam = await caminho(ip: ip, portaRP: portaRP, tipo: tipo)
        r["vpnAtiva"] = cam.tunel
        if tipo == .rppairing {
            r["remotePairingResponde"] = cam.porta != nil
            if let p = cam.porta { r["portaRP"] = Int(p) }
        }

        if lerAparelho, let porta = cam.porta, let p = lerPareamento() {
            do {
                let perfis = try await Aparelho.perfisInstalados(pareamento: p, ip: ip, portaRP: porta)
                let meus = perfis.compactMap { try? ProvisioningProfile(data: $0) }.filter { combina($0, bid: bid) }
                if let melhor = meus.map({ $0.expirationDate }).max() {
                    r["validadeNoAparelho"] = iso(melhor)
                    if melhor > (validade ?? .distantPast) { validade = melhor }
                }
                r["perfisNoAparelho"] = meus.count
            } catch {
                r["erroAparelho"] = error.localizedDescription
            }
        }
        if let validade {
            r["validade"] = iso(validade)
            r["diasRestantes"] = (validade.timeIntervalSinceNow / 86400 * 10).rounded() / 10
        }
        return r
    }

    private func combina(_ p: ProvisioningProfile, bid: String) -> Bool {
        let b = p.bundleIdentifier.lowercased()
        return b == bid.lowercased() || b.hasSuffix("." + bid.lowercased())
    }

    // MARK: login

    func entrar(appleID: String, senha: String) async throws -> [String: Any] {
        try comecar()
        defer { terminar() }
        let anisette = try await obterAnisette()
        let auth = try await portal.authenticate(appleID: appleID, password: senha, anisetteData: anisette,
                                                 xcodeVersion: xcodeVersion,
                                                 machinePassword: nil,
                                                 accountRepairHandler: DeveloperPortal.defaultAccountRepairHandler,
                                                 verificationHandler: { [weak self] pedido in
            guard let self else { throw DeveloperPortalError.userCancelled }
            return try await self.pedirCodigo(pedido)
        })
        Cofre.gravar(.appleID, appleID.trimmingCharacters(in: .whitespacesAndNewlines))
        Cofre.gravar(.senha, senha)
        Cofre.gravar(.dsid, auth.session.dsid)
        Cofre.gravar(.token, auth.session.authToken)
        let times = (try? await portal.fetchTeams(for: auth.account, session: auth.session)) ?? []
        return [
            "nome": auth.account.name,
            "appleId": mascarar(appleID),
            "times": times.map { ["id": $0.identifier, "nome": $0.name, "tipo": $0.type.rawValue] }
        ]
    }

    func sair() { Cofre.apagarLogin() }

    private func pedirCodigo(_ pedido: TwoFactorRequest) async throws -> TwoFactorResponse {
        if case .selectDeliveryMethod(let preferido, let telefones) = pedido {
            telefoneSMS = telefones.first?.id
            if preferido == .trustedDevice || telefones.isEmpty { return .requestTrustedDevice }
            return .requestSMS(phoneID: telefones[0].id)
        }
        var info: [String: Any] = ["modo": pedido.mode?.rawValue ?? "trustedDevice"]
        if let e = pedido.error { info["erro"] = e }
        switch pedido {
        case .sms(let tel, let ativo, _), .voice(let tel, let ativo, _):
            telefoneSMS = ativo
            info["telefone"] = tel.first(where: { $0.id == ativo })?.number ?? tel.first?.number ?? ""
        default: break
        }
        return try await withCheckedThrowingContinuation { cont in
            trava.lock()
            let antigo = pedidoCodigo
            pedidoCodigo = cont
            trava.unlock()
            antigo?.resume(throwing: DeveloperPortalError.userCancelled)
            DispatchQueue.main.async { self.aoPedirCodigo?(info) }
        }
    }

    /// Resposta do JS: código digitado, pedido de SMS ou cancelamento.
    @discardableResult
    func responderCodigo(codigo: String?, sms: Bool, cancelar: Bool) -> Bool {
        trava.lock()
        let cont = pedidoCodigo
        pedidoCodigo = nil
        trava.unlock()
        guard let cont else { return false }
        if cancelar {
            cont.resume(throwing: DeveloperPortalError.userCancelled)
        } else if sms {
            cont.resume(returning: .requestSMS(phoneID: telefoneSMS ?? ""))
        } else {
            let c = (codigo ?? "").filter { $0.isNumber }
            cont.resume(returning: .verificationCode(c))
        }
        return true
    }

    // MARK: anisette (servidores remotos padrão do SideStore)

    private func obterAnisette() async throws -> AnisetteData {
        // Uma vez só, com o conserto novo: apaga o registro do aparelho feito com o cabeçalho antigo ("Reset adi.pb").
        if d.integer(forKey: kCabecalho) < 1 {
            Cofre.gravar(.adiBlob, nil)
            d.removeObject(forKey: kAnisette)
            d.set(1, forKey: kCabecalho)
        }
        var servidores: [URL] = servidoresMac.compactMap { URL(string: $0) }
        if let lista = try? await AnisetteDataManager.shared.fetchServerList(from: listaServidores) {
            for u in lista.servers.filter({ !$0.isHidden }).compactMap({ URL(string: $0.address) }) where !servidores.contains(u) {
                servidores.append(u)
            }
        }
        for s in servidoresReserva { if let u = URL(string: s), !servidores.contains(u) { servidores.append(u) } }
        let ultimo = d.string(forKey: kAnisette)
        let inicio = servidores.firstIndex(where: { $0.absoluteString == ultimo }) ?? 0
        let blob = Cofre.ler(.adiBlob).flatMap { Data(base64Encoded: $0) }
        var cabecalhos = AnisetteRequestHeaders()
        cabecalhos.clientInfo = clientInfoOK
        cabecalhos.userAgent = userAgentOK
        var (dados, novoBlob) = try await AnisetteDataManager.shared.fetchAnisetteDataWithFailover(
            servers: servidores,
            startIndex: inicio,
            identifier: Cofre.anisetteUUID(),
            existingAdiBlob: blob,
            headers: cabecalhos,
            onError: nil,
            onSuccess: { url in UserDefaults.standard.set(url.absoluteString, forKey: "agendaRenovacao.ultimoAnisette") }
        )
        if let novoBlob { Cofre.gravar(.adiBlob, novoBlob.base64EncodedString()) }
        // O servidor devolve o cabeçalho dele (com Xcode): troca pelo que a Apple aceita antes de falar com ela.
        dados.clientInfo = clientInfoOK
        dados.userAgent = userAgentOK
        return dados
    }

    /// Sessão do portal: reaproveita dsid + token (como o AuthManager do SideStore); se não valer mais,
    /// entra de novo com a senha guardada (pode pedir 2FA pelo mesmo evento).
    func sessao() async throws -> (Account, Session) {
        let anisette = try await obterAnisette()
        if let dsid = Cofre.ler(.dsid), let token = Cofre.ler(.token) {
            let s = Session(dsid: dsid, authToken: token, anisetteData: anisette, xcodeVersion: xcodeVersion)
            if let conta = try? await portal.fetchAccount(session: s) { return (conta, s) }
        }
        guard let id = Cofre.ler(.appleID), let senha = Cofre.ler(.senha) else {
            throw FalhaRenovacao("Entre com o Apple ID primeiro.")
        }
        let auth = try await portal.authenticate(appleID: id, password: senha, anisetteData: anisette,
                                                 xcodeVersion: xcodeVersion,
                                                 machinePassword: nil,
                                                 accountRepairHandler: DeveloperPortal.defaultAccountRepairHandler,
                                                 verificationHandler: { [weak self] pedido in
            guard let self else { throw DeveloperPortalError.userCancelled }
            return try await self.pedirCodigo(pedido)
        })
        Cofre.gravar(.dsid, auth.session.dsid)
        Cofre.gravar(.token, auth.session.authToken)
        return (auth.account, auth.session)
    }

    // MARK: renovação

    func renovar(ip: String, portaRP: UInt16) async throws -> [String: Any] {
        try comecar()
        defer { terminar() }
        do {
            let r = try await renovarDeFato(ip: ip, portaRP: portaRP)
            d.removeObject(forKey: kErro)
            return r
        } catch {
            d.set("\(iso(Date())): \(error.localizedDescription)", forKey: kErro)
            throw error
        }
    }

    private func renovarDeFato(ip: String, portaRP: UInt16) async throws -> [String: Any] {
        guard let pareamento = lerPareamento() else {
            throw FalhaRenovacao("Importe o arquivo de pareamento (pairing file) primeiro.")
        }
        let tipo = try Aparelho.tipo(de: pareamento)
        let cam = await caminho(ip: ip, portaRP: portaRP, tipo: tipo)
        guard let portaRP = cam.porta else {
            throw FalhaRenovacao(PortaRP.mensagemSemResposta(ip: ip, tunel: cam.tunel, testadas: cam.testadas))
        }
        guard let bid = Bundle.main.bundleIdentifier else { throw FalhaRenovacao("Sem bundle id.") }
        let emb = perfilEmbutido()

        let (conta, s) = try await sessao()
        let times = try await portal.fetchTeams(for: conta, session: s)
        guard let time = times.first(where: { $0.identifier == emb?.teamID }) ?? times.first else {
            throw FalhaRenovacao("Nenhum time de desenvolvedor nesta conta.")
        }
        if let t = emb?.teamID, t != time.identifier {
            throw FalhaRenovacao("O app foi assinado pelo time \(t), mas este Apple ID é do time \(time.identifier). Entre com o mesmo Apple ID usado no AltStore.")
        }

        // App ID do próprio app (o AltStore registra com sufixo do time, ex.: com.lgrsv.agenda.XXXXXXXXXX).
        let appIDs = try await portal.fetchAppIDs(for: time, session: s)
        var appID = appIDs.first(where: { $0.bundleIdentifier.lowercased() == bid.lowercased() })
        if appID == nil {
            appID = try await portal.addAppID(withName: "Agenda", bundleIdentifier: bid, team: time, session: s)
        }
        guard let appID else { throw FalhaRenovacao("App ID não encontrado.") }

        let perfil = try await portal.downloadProvisioningProfile(for: appID, isTeamProfile: true, subPlatform: nil,
                                                                  deviceType: .iPhone, team: time, session: s)
        guardarPerfil(perfil)   // 29/11/2026: base da atualização sem login (Atualizador.swift)
        var aviso: String? = nil
        if let emb, !emb.certificados.isEmpty {
            let novos = Set(certificados(perfil.data))
            if !novos.isEmpty && Set(emb.certificados).isDisjoint(with: novos) {
                aviso = "O certificado que assinou o app não está no perfil novo (pode ter sido revogado). Se o app não abrir, reinstale pelo AltStore."
            }
        }

        try await Aparelho.instalarPerfil(perfil.data, pareamento: pareamento, ip: ip, portaRP: portaRP)

        d.set(perfil.expirationDate, forKey: kValidade)
        d.set(Date(), forKey: kUltima)
        var r: [String: Any] = [
            "validade": iso(perfil.expirationDate),
            "diasRestantes": (perfil.expirationDate.timeIntervalSinceNow / 86400 * 10).rounded() / 10,
            "perfil": perfil.name,
            "uuid": perfil.uuid.uuidString,
            "appId": appID.bundleIdentifier,
            "teamId": time.identifier
        ]
        if let aviso { r["aviso"] = aviso }
        return r
    }

    // MARK: util

    func comecar() throws {
        trava.lock(); defer { trava.unlock() }
        if ocupado { throw FalhaRenovacao("Já existe uma operação em andamento.") }
        ocupado = true
    }

    func terminar() {
        trava.lock(); ocupado = false; trava.unlock()
    }

    func iso(_ data: Date) -> String { ISO8601DateFormatter().string(from: data) }

    private func mascarar(_ email: String) -> String {
        let partes = email.split(separator: "@", maxSplits: 1).map(String.init)
        guard partes.count == 2, let primeira = partes[0].first else { return "***" }
        return "\(primeira)***@\(partes[1])"
    }
}
