import Foundation

// tcpdump's extra hex lines are consumed only in memory. Forward a validated
// UDP header plus an anonymous stream number and RTP sequence when available.
enum VoiceHeaders {
    private static func rtp(_ bytes: [UInt8], _ row: VoicePacket) -> (UInt32, Int)? {
        func word(_ i: Int) -> Int { Int(bytes[i]) * 256 + Int(bytes[i + 1]) }
        guard bytes.count >= 40, row.length >= 12 else { return nil }
        // -xx retains the variable pktap and link headers. Validate the
        // candidate IP/UDP header against the decoded ports and UDP length.
        for ip in 0...(bytes.count - 40) {
            let udp: Int
            switch bytes[ip] >> 4 {
            case 4:
                let header = Int(bytes[ip] & 15) * 4
                guard header >= 20, bytes[ip + 9] == 17, word(ip + 6) & 0x3fff == 0,
                      word(ip + 2) == header + 8 + row.length else { continue }
                udp = ip + header
            case 6:
                guard bytes[ip + 6] == 17, word(ip + 4) == row.length + 8 else { continue }
                udp = ip + 40
            default: continue
            }
            let h = udp + 8
            guard h + 12 <= bytes.count, word(udp) == row.sourcePort,
                  word(udp + 2) == row.destinationPort, word(udp + 4) == row.length + 8,
                  bytes[h] >> 6 == 2, bytes[h + 1] & 127 >= 96,
                  12 + Int(bytes[h] & 15) * 4 <= row.length else { continue }
            let ssrc = UInt32(word(h + 8)) << 16 | UInt32(word(h + 10))
            return (ssrc, word(h + 2))
        }
        return nil
    }

    static func filter() {
        var streams = [UInt32: Int]()
        var pending: VoicePacket?
        var bytes = [UInt8]()
        func flush() {
            guard let packet = pending else { return }
            var line = packet.header
            if let (ssrc, seq) = rtp(bytes, packet) {
                if streams[ssrc] == nil { streams[ssrc] = streams.count + 1 }
                line += " RTP? \(streams[ssrc]!) \(seq)"
            }
            print(line)
        }
        while let line = readLine() {
            if line.utf8.first == 9 || line.utf8.first == 32 {
                guard pending != nil, bytes.count < 256, let colon = line.firstIndex(of: ":") else { continue }
                var high: UInt8?
                for c in line[line.index(after: colon)...].utf8 {
                    let nibble: UInt8
                    switch c {
                    case 48...57: nibble = c - 48
                    case 97...102: nibble = c - 87
                    case 65...70: nibble = c - 55
                    default: continue
                    }
                    if let top = high { bytes.append(top << 4 | nibble); high = nil }
                    else { high = nibble }
                }
            } else {
                flush()
                pending = VoicePacket(line)
                bytes.removeAll(keepingCapacity: true)
            }
        }
        flush()
    }
}

private struct VoicePacket {
    var time: Int
    let interface: String
    let incoming: Bool
    let local: String
    let peer: String
    let sourcePort: Int
    let destinationPort: Int
    let length: Int
    let stream: Int?
    let sequence: Int?
    let header: String
    var localPort: Int { incoming ? destinationPort : sourcePort }

    init?(_ line: String) {
        let f = line.split(separator: " ")
        guard f.count >= 10, f[1].first == "(", f[1].last == ",",
              f[2] == "in)" || f[2] == "out)", f[3] == "IP" || f[3] == "IP6",
              f[5] == ">", f[6].last == ":", f[7] == "UDP,", f[8] == "length",
              let length = Int(f[9]), (0...65535).contains(length),
              let time = clockMicros(f[0]) else { return nil }
        let src = f[4], dst = f[6].dropLast()
        guard let a = src.lastIndex(of: "."), let b = dst.lastIndex(of: "."),
              let sport = UInt16(src[src.index(after: a)...]), let dport = UInt16(dst[dst.index(after: b)...]) else { return nil }
        self.time = time
        interface = String(f[1].dropFirst().dropLast())
        incoming = f[2] == "in)"
        local = String(incoming ? dst : src)
        peer = String(incoming ? src : dst)
        sourcePort = Int(sport)
        destinationPort = Int(dport)
        self.length = length
        stream = f.count == 13 && f[10] == "RTP?" ? Int(f[11]) : nil
        sequence = stream == nil ? nil : UInt16(f[12]).map(Int.init)
        header = f.prefix(10).joined(separator: " ")
    }
}

private let day = 86_400_000_000
private func clockMicros(_ value: Substring) -> Int? {
    let parts = value.split(separator: ":")
    guard parts.count == 3, let h = Int(parts[0]), let m = Int(parts[1]),
          let s = Double(parts[2]), (0..<24).contains(h), (0..<60).contains(m), s >= 0, s < 60 else { return nil }
    return (h * 3600 + m * 60) * 1_000_000 + Int((s * 1_000_000).rounded())
}

private func clockString(_ time: Int) -> String {
    let t = (time % day) / 1_000_000
    return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
}

private func ms(_ t: Int) -> String { String(format: "%.2f", Double(t) / 1000) }

private func latency(_ times: [Int]) -> String {
    guard !times.isEmpty else { return "нет данных" }
    let a = times.sorted()
    let median = (a[(a.count - 1) / 2] + a[a.count / 2]) / 2
    return "медиана \(ms(median)) мс, p95 \(ms(a[(a.count * 95 - 1) / 100])) мс, максимум \(ms(a.last!)) мс"
}

// Count holes only within an observed sequence range. Late arrivals fill
// holes. Treat large jumps as a new sequence, not thousands of lost packets.
private struct SequenceStats {
    var highest: Int?
    var first = 0
    var seen = [Int: Int]()
    var repeatDelays = [Int]()
    var late = 0, duplicates = 0, resets = 0, gaps = 0
    mutating func add(_ n: Int, at time: Int) {
        guard let top = highest else { highest = n; first = n; seen[n] = time; return }
        let delta = ((n - top + 32768) & 65535) - 32768
        let current = top + delta
        if abs(delta) > 1024 {
            resets += 1
            first = n
            seen.removeAll()
            highest = n
            seen[n] = time
        } else if let original = seen[current] {
            duplicates += 1
            if time >= original { repeatDelays.append(time - original) }
            return
        } else if delta > 0 {
            gaps += delta - 1
            highest = current
        } else {
            late += 1
            if current > first { gaps -= 1 }
        }
        if abs(delta) <= 1024 { seen[current] = time }
    }
}

private struct Sample {
    let time: Int
    let stream: Int?
    let seq: Int?
}

private struct Flow {
    let port: Int
    let local: String
    let peer: String
    var start: Int
    var end: Int
    var tunnel = [Int](), matched = [Int](), incoming = [Int](), outgoing = [Int]()
    var incomingBytes = 0, outgoingBytes = 0
    var delays = [Int](), replies = [Int]()
    var probes = 0, lastProbe: Int?
    var discovery = false, discoveryReply = false
    var sequences = [String: SequenceStats]()
    var pending = [Int: [Sample]]()
    var lastMedia: Int?, pause = 0, pauseAt = 0
    // Voice and screen sharing can both send 8-byte probes. Look for a
    // sustained stream of large datagrams before inferring a voice session.
    var likelyVideo: Bool {
        let packets = max(incoming.count, outgoing.count)
        let bytes = max(incomingBytes, outgoingBytes)
        return packets > 0 && bytes > 1_000_000 && bytes / packets > 850
    }
    var likelyVoice: Bool { !likelyVideo && (probes >= 2 || discovery || !replies.isEmpty) }
    var role: String {
        if discovery && incoming.isEmpty { return "попытка подключения" }
        if likelyVideo { return "возможная демонстрация или видео" }
        if likelyVoice { return "вероятный голос" }
        return "UDP"
    }
    var endpoint: String {
        guard let dot = peer.lastIndex(of: ".") else { return peer }
        let host = peer[..<dot]
        return (host.contains(":") ? "[\(host)]" : String(host)) + ":" + peer[peer.index(after: dot)...]
    }

    mutating func add(_ p: VoicePacket) {
        let t = p.time
        end = t
        if p.interface == "utun50" {
            tunnel.append(t)
            pending[p.length, default: []].append(Sample(time: t, stream: p.stream, seq: p.sequence))
            return
        }
        if let stream = p.stream, let seq = p.sequence {
            sequences["\(p.incoming ? "вход" : "выход") #\(stream)", default: SequenceStats()].add(seq, at: t)
        }
        if p.incoming {
            incoming.append(t)
            incomingBytes += p.length
            if p.length == 74 && discovery { discoveryReply = true }
            if p.length == 8, let send = lastProbe, t >= send, t - send <= 2_000_000 {
                replies.append(t - send)
                lastProbe = nil
            }
        } else {
            outgoing.append(t)
            outgoingBytes += p.length
            if p.length == 74 { discovery = true }
            if p.length == 8 { probes += 1; lastProbe = t }
            if p.stream != nil || (p.length > 150 && p.length != 1200) {
                if let prev = lastMedia, t - prev > pause { pause = t - prev; pauseAt = prev }
                lastMedia = t
            }
            pending[p.length]?.removeAll { t - $0.time > 250_000 }
            if let index = pending[p.length]?.firstIndex(where: { sample in
                t >= sample.time && (sample.stream == nil || p.stream == nil ||
                    (sample.stream == p.stream && sample.seq == p.sequence))
            }), let sample = pending[p.length]?.remove(at: index) {
                matched.append(sample.time)
                delays.append(t - sample.time)
            }
        }
    }
}

private struct VoiceRoute {
    let time: String
    var counters = [String: (packets: UInt64, bytes: UInt64)]()
}

enum VoiceReport {
    static func summary(_ text: String, marks: [String] = []) -> String {
        var ports = Set<Int>(), devices = Set<String>(), pids = Set<String>()
        var service = 0, unhealthy = 0, dropped: Int?, captured: Int?
        var rows = [VoicePacket]()
        var routes = [VoiceRoute]()
        var mode: String?
        var missingPF = false
        var offset = 0
        text.enumerateLines { line, _ in
            if line.hasPrefix("Прямой голос Discord · ") {
                mode = line.hasSuffix("disabled") ? "выключен" : "включён"
            } else if line.hasPrefix("PF-UNKNOWN ") {
                missingPF = true
            } else if line.hasPrefix("PF-VOICE ") {
                routes.append(VoiceRoute(time: String(line.dropFirst(9))))
            } else if line.hasPrefix("PF-RULE "), !routes.isEmpty {
                let f = line.split(separator: " ")
                if f.count == 5, let packets = UInt64(f[3]), let bytes = UInt64(f[4]) {
                    routes[routes.count-1].counters[String(f[1]) + " " + String(f[2])] = (packets, bytes)
                }
            } else if line.hasPrefix("udp4 ") || line.hasPrefix("udp6 ") {
                if let arrow = line.range(of: "<->"), let port = line[..<arrow.lowerBound].split(separator: ":").last.flatMap({ Int($0) }) {
                    ports.insert(port)
                }
            } else if line.contains("interface:"), let name = line.split(separator: " ").last, name.hasPrefix("en") {
                devices.insert(String(name))
            } else if line.hasPrefix("Состояние службы:") {
                service += 1
                if !line.hasPrefix("Состояние службы: 0;") { unhealthy += 1 }
                if let id = line.components(separatedBy: "PID: ").last?.split(separator: " ").first, Int(id) != nil { pids.insert(String(id)) }
            } else if line.contains("dropped by kernel") { dropped = Int(line.prefix { $0.isNumber }) }
            else if line.contains("packet") && line.hasSuffix("captured") { captured = Int(line.prefix { $0.isNumber }) }
            else if line.first?.isNumber == true, var p = VoicePacket(line) {
                if let last = rows.last, p.time + offset < last.time - day / 2 { offset += day }
                p.time += offset
                rows.append(p)
            }
        }

        var groups = [String: Flow]()
        for p in rows where ports.contains(p.localPort) {
            guard (p.interface == "utun50" && !p.incoming) || devices.contains(p.interface) else { continue }
            let key = p.local + " " + p.peer
            groups[key, default: Flow(port: p.localPort, local: p.local, peer: p.peer, start: p.time, end: p.time)].add(p)
        }
        let flows = groups.values.sorted { $0.start < $1.start }
        let sent = flows.reduce(0) { $0 + $1.tunnel.count }
        let times = flows.flatMap { $0.delays }
        var result = ["СВОДКА ЗВОНКА"]
        var warnings = [String]()
        if let first = rows.first, let last = rows.last {
            result.append("Захват с \(clockString(first.time)) до \(clockString(last.time)) · \(rows.count) UDP-пакетов · потоков по портам Discord — \(flows.count)")
        }
        if captured == 80000 { warnings.append("Достигнут предел 80 000 пакетов. Конец звонка мог не попасть в запись.") }
        if let captured, captured != rows.count { warnings.append("Распознано \(rows.count) из \(captured) заголовков. Отчёт неполный.") }
        if let count = dropped, count > 0 { warnings.append("Ядро пропустило при захвате \(count) пакетов. По этой записи нельзя оценить потери.") }
        if dropped == nil { warnings.append("Нет статистики потерь при захвате.") }
        if rows.isEmpty { warnings.append("Нет подходящих UDP-заголовков. Проверьте раздел «Статистика захвата».") }
        else if ports.isEmpty || flows.isEmpty { warnings.append("Не удалось связать трафик с UDP-сокетами Discord.") }
        if devices.count != 1 { warnings.append("Физический интерфейс изменился или не определён. Сопоставление ограничено.") }
        if service > 0 { result.append("Служба активна в \(service - unhealthy) из \(service) проверок · процессов движка — \(pids.count)") }
        if unhealthy > 0 || pids.count > 1 { warnings.append("Проверьте смену PID и состояние службы в подробностях.") }
        if let mode { result.append("Прямой голос Discord в настройках · \(mode)") }
        if missingPF { warnings.append("Часть снимков правил PF недоступна.") }
        var events = [String]()
        var observedDirect = false
        for flow in flows {
            let key = flow.local + " " + flow.peer
            var installed = false
            var last: (packets: UInt64, bytes: UInt64)?
            for route in routes {
                let counters = route.counters[key]
                if (counters != nil) != installed {
                    installed.toggle()
                    let action = installed ? "Прямое правило PF обнаружено" : "Прямое правило PF снято"
                    events.append("\(route.time)  \(action) · \(flow.port) ↔ \(flow.endpoint)")
                }
                if let counters { last = counters }
            }
            if let last {
                if last.packets > 0 && !flow.outgoing.isEmpty { observedDirect = true }
                let status = installed ? "есть" : "снято"
                result.append("PF · последнее наблюдение · правило \(status) · \(flow.port) ↔ \(flow.endpoint) · последний счётчик правила \(last.packets) пак. (\(last.bytes) Б)")
            }
        }
        if sent > 0 {
            result.append("utun50 → \(devices.sorted().joined(separator: ", ")) · сопоставлено \(times.count) из \(sent) исходящих пакетов")
            result.append("Задержка на Mac · \(latency(times))")
            if times.count < sent { warnings.append("Без пары на физическом интерфейсе — \(sent - times.count). Возможны задержка, граница захвата или потеря.") }
        } else if observedDirect {
            result.append("Исходящие видны на физическом интерфейсе. При прямой передаче это ожидаемо.")
        } else if routes.isEmpty && !flows.isEmpty && !missingPF {
            warnings.append("В этой записи нет снимков PF. Маршрут можно оценить только по интерфейсам.")
        } else { warnings.append("Нет исходящих на utun50. Прямой маршрут по снимкам PF подтвердить не удалось.") }

        var previous = [String: Flow]()
        for flow in flows where flow.likelyVoice && flow.outgoing.count > 1 && !flow.incoming.isEmpty {
            let recent = previous.values.filter { flow.start >= $0.end - 500_000 && flow.start - $0.end <= 10_000_000 }
            if let prior = recent.first(where: { $0.peer == flow.peer }) ?? recent.max(by: { $0.end < $1.end }) {
                if prior.peer == flow.peer {
                    if prior.port != flow.port {
                        events.append("\(clockString(flow.start))  Сменился локальный порт \(prior.port) → \(flow.port) для \(flow.endpoint). Возможно переподключение.")
                    }
                } else {
                    events.append("\(clockString(flow.start))  Возможная смена сервера \(prior.endpoint) → \(flow.endpoint).")
                }
            }
            previous[flow.peer] = flow
        }
        for f in flows where f.discovery && f.incoming.isEmpty {
            events.append("\(clockString(f.start))  Нет входящих пакетов после запроса на \(f.endpoint), локальный порт \(f.port).")
        }
        if !warnings.isEmpty { result += ["", "ОГРАНИЧЕНИЯ ЗАПИСИ"] + warnings }
        if !events.isEmpty { result += ["", "СОБЫТИЯ"] + events }
        if !marks.isEmpty { result += ["", "МЕТКИ ПРОБЛЕМЫ СО ЗВУКОМ"] }
        for mark in marks {
            guard var t = clockMicros(mark[...]) else { continue }
            if let first = rows.first, t < first.time - day / 2 { t += day }
            result.append("\(mark)  ±3 с · исходящие с utun50 / сопоставленные / входящие / исходящие на физическом интерфейсе")
            func near(_ list: [Int]) -> Int { list.filter { abs($0 - t) <= 3_000_000 }.count }
            let around = flows.filter { $0.end >= t - 3_000_000 && $0.start <= t + 3_000_000 }
            if around.isEmpty { result.append("В этом интервале пакетов Discord не видно.") }
            for f in around { result.append("  \(f.port) · \(f.role) · \(near(f.tunnel)) / \(near(f.matched)) / \(near(f.incoming)) / \(near(f.outgoing))") }
        }

        result += ["", "ПОТОКИ DISCORD"]
        for f in flows {
            result.append("\(clockString(f.start))–\(clockString(f.end))  \(f.role) · порт \(f.port) ↔ \(f.endpoint)")
            result.append("  Физический интерфейс · выход \(f.outgoing.count) пак. (\(f.outgoingBytes) Б), вход \(f.incoming.count) пак. (\(f.incomingBytes) Б)")
            if !f.tunnel.isEmpty { result.append("  Совпало \(f.matched.count)/\(f.tunnel.count) · \(latency(f.delays))") }
            if f.discovery { result.append("  Возможный IP Discovery · \(f.discoveryReply ? "виден ответ 74 Б" : "ответ 74 Б не виден")") }
            if f.probes > 0 { result.append("  Вероятные keepalive · ответы \(f.replies.count)/\(f.probes) · \(latency(f.replies))") }
            if f.likelyVoice && f.pause >= 1_000_000 {
                result.append("  Наибольшая пауза между исходящими медиапакетами с \(clockString(f.pauseAt)) · \(ms(f.pause)) мс. Возможна тишина.")
            }
            for k in f.sequences.keys.sorted() {
                let s = f.sequences[k]!
                result.append("  RTP? \(k) · пропуски номеров \(s.gaps), вне порядка \(s.late), повторы \(s.duplicates), скачки \(s.resets)")
                if !s.repeatDelays.isEmpty { result.append("  Интервал до повтора номера · \(latency(s.repeatDelays))") }
            }
        }
        result += ["", "КАК ЧИТАТЬ ОТЧЁТ",
            "Правила PF проверяются примерно каждые две секунды. Время события относится к снимку. Счётчик может включать пакеты до начала записи и сбрасывается при замене правил.",
            "Повтор номера RTP сам по себе не подтверждает потерю или повторную отправку приложением.",
            "Совпадение по адресам, портам, размеру и доступным данным RTP за 250 мс показывает путь до интерфейса Mac. Доставка собеседнику и работа микрофона неизвестны.",
            "Роли потоков и переподключения предположительны. Пары keepalive определяются по размеру 8 Б и интервалу до 2 с. Дополнительные пакеты стратегии могут увеличить счётчик выхода.",
            "RTP? означает похожий на RTP заголовок. Пропуски в записи не доказывают сетевые потери. Отсутствие строк RTP означает, что подходящие заголовки не распознаны."]
        return result.joined(separator: "\n") + "\n"
    }
}
