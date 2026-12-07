// PortaRP.swift — regras puras (só Foundation) para achar a porta do RemotePairing pela VPN do LocalDevVPN.
// A porta do RemotePairing (remotepairingd) não é fixa: 49152 é só a mais comum. O SideStore testa a porta
// guardada e, se não responder, descobre a porta certa pelo Bonjour (_remotepairing._tcp, interface lo0)
// e guarda a descoberta (SideStore: MinimuxerWrapper.resolveDiscoveredRemotePairingPort,
// UserDefaults.lastDiscoveredRemotePairingPort). Testado em Testes/PortaRPTeste.swift (CI).
// Parte do plugin AgendaRenovacao (AGPL-3.0).
import Foundation

enum PortaRP {
    static let padrao: UInt16 = 49152
    static let lockdown: UInt16 = 62078

    /// Portas do RemotePairing a testar, em ordem: a pedida pelo JS, a última que funcionou e a padrão.
    /// Sem repetir, sem zero e sem a porta do lockdown.
    static func candidatas(pedida: UInt16, ultimaQueFuncionou: Int) -> [UInt16] {
        var saida: [UInt16] = []
        func incluir(_ p: Int) {
            guard (1...65535).contains(p) else { return }
            let u = UInt16(p)
            if u != lockdown && !saida.contains(u) { saida.append(u) }
        }
        incluir(Int(pedida))
        incluir(ultimaQueFuncionou)
        incluir(Int(padrao))
        return saida
    }

    /// Entre os serviços _remotepairing._tcp achados pelo Bonjour, fica com o da interface de loopback
    /// (lo0, o próprio iPhone), como o SideStore; senão, o primeiro.
    static func escolherServico(_ interfacesPorServico: [[String]]) -> Int? {
        if let i = interfacesPorServico.firstIndex(where: { $0.contains { $0.hasPrefix("lo") } }) { return i }
        return interfacesPorServico.isEmpty ? nil : 0
    }

    /// Texto do erro quando o RemotePairing não responde. `tunel` = o lockdownd (62078) respondeu pela VPN.
    static func mensagemSemResposta(ip: String, tunel: Bool, testadas: [UInt16]) -> String {
        if !tunel {
            return "A VPN do LocalDevVPN não está respondendo em \(ip). Ligue o LocalDevVPN e tente de novo."
        }
        let lista = testadas.map(String.init).joined(separator: ", ")
        return "O LocalDevVPN responde em \(ip), mas o RemotePairing do iPhone não atendeu nas portas \(lista) "
            + "e não foi achado pela rede local. Confira em Ajustes > Privacidade > Rede Local se a Agenda está ligada "
            + "e tente de novo; se continuar, gere o arquivo de pareamento de novo no iloader."
    }
}
