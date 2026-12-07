// Testes das regras puras de PortaRP.swift (rodam no CI, no macOS):
//   swiftc -o /tmp/portarp plugins/agenda-renovacao/ios/Sources/AgendaRenovacaoPlugin/PortaRP.swift \
//          plugins/agenda-renovacao/Testes/main.swift && /tmp/portarp
import Foundation

var falhas = 0
func confere<T: Equatable>(_ obtido: T, _ esperado: T, _ nome: String) {
    if obtido == esperado { print("ok   \(nome)") } else { falhas += 1; print("FALHA \(nome): \(obtido) != \(esperado)") }
}

// candidatas
confere(PortaRP.candidatas(pedida: 49152, ultimaQueFuncionou: 0), [49152], "sem descoberta: só a padrão")
confere(PortaRP.candidatas(pedida: 49152, ultimaQueFuncionou: 49153), [49152, 49153], "pedida padrão + última descoberta")
confere(PortaRP.candidatas(pedida: 50001, ultimaQueFuncionou: 49153), [50001, 49153, 49152], "pedida, última, padrão")
confere(PortaRP.candidatas(pedida: 49152, ultimaQueFuncionou: 49152), [49152], "sem repetir")
confere(PortaRP.candidatas(pedida: 62078, ultimaQueFuncionou: 70000), [49152], "ignora lockdown e porta inválida")

// escolherServico
confere(PortaRP.escolherServico([]), nil, "nenhum serviço")
confere(PortaRP.escolherServico([["en0"], ["lo0"]]), 1, "prefere loopback")
confere(PortaRP.escolherServico([["en0"], ["utun4"]]), 0, "sem loopback: o primeiro")

// mensagens
confere(PortaRP.mensagemSemResposta(ip: "10.7.0.1", tunel: false, testadas: [49152]).hasPrefix("A VPN do LocalDevVPN não está respondendo em 10.7.0.1"),
        true, "túnel parado: mensagem antiga")
let m = PortaRP.mensagemSemResposta(ip: "10.7.0.1", tunel: true, testadas: [49152, 49153])
confere(m.contains("LocalDevVPN responde") && m.contains("49152, 49153") && m.contains("Rede Local"), true, "túnel ok, RemotePairing calado")

if falhas > 0 { print("\(falhas) falha(s)"); exit(1) }
print("todos os testes passaram")
