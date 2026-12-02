import Foundation
import AVFoundation
import Network
import CryptoKit

// MARK: - 主引擎：客户端连接、音频收发、主机服务、UDP 发现
final class WalkieEngine: ObservableObject {
    @Published var status = "未连接"
    @Published var peersText = "在线设备：-"
    @Published var discovered: [String: String] = [:]   // IP -> 频道名
    @Published var talkText = ""
    @Published var isHost = false
    @Published var channel = ""

    /// 是否已连上频道（供界面判断）
    var connected: Bool { status == "已连接" }

    private var ws: URLSessionWebSocketTask?
    private var host: WalkieHost?
    private var beaconTimer: Timer?
    private var discoverer: UDPDiscoverer?
    private var audio = AudioPipeline()
    private var myId = 0
    private var talking = false
    private var currentTalkerId = -1

    func startHost(pwd: String, nick: String) {
        disconnect()
        currentPwd = pwd
        isHost = true
        channel = String(WalkieHost.sha256(pwd).prefix(6)).uppercased()
        host = WalkieHost(pwd: pwd, nick: nick)
        host?.start()
        startBeacon(nick: nick)
        connect(host: "127.0.0.1", pwd: pwd, nick: nick)
    }

    func join(host ip: String, pwd: String, nick: String) {
        disconnect()
        currentPwd = pwd
        discoverer = UDPDiscoverer { [weak self] ip, name, _ in
            DispatchQueue.main.async { self?.discovered[ip] = name }
        }
        discoverer?.start()
        connect(host: ip, pwd: pwd, nick: nick)
    }

    func disconnect() {
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        host?.stop(); host = nil
        beaconTimer?.invalidate(); beaconTimer = nil
        discoverer?.stop(); discoverer = nil
        audio.stopCapture()
        talking = false
        publishStatus("未连接")
        publishPeers("在线设备：-", talk: "")
    }

    private func connect(host: String, pwd: String, nick: String) {
        guard let url = URL(string: "ws://\(host):8080") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        ws = task
        sendJSON(["type": "hello", "name": nick, "pwd": pwd])
        publishStatus("连接中…")
        receiveLoop()
    }

    private func receiveLoop() {
        ws?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handle(text)
                case .data(let data):
                    self.audio.play(data)
                @unknown default:
                    break
                }
            case .failure:
                self.publishStatus("连接失败")
            }
            self.receiveLoop()
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let json = obj as? [String: Any],
              let type = json["type"] as? String else { return }
        switch type {
        case "welcome":
            myId = json["id"] as? Int ?? 0
            publishStatus("已连接")
            publishPeers(peersText, talk: "")
        case "auth-failed":
            publishStatus(json["reason"] as? String ?? "口令错误")
            disconnect()
        case "peers":
            let arr = (json["peers"] as? [[String: Any]]) ?? []
            let text = arr.map { p -> String in
                let id = p["id"] as? Int ?? -1
                let name = p["name"] as? String ?? "?"
                if id == myId { return "我（\(name)）" }
                if id == currentTalkerId { return "📣\(name)" }
                return name
            }.joined(separator: "  ")
            publishPeers("在线 \(arr.count) 台：" + text, talk: talkText)
        case "talk-granted":
            talking = true
            publishPeers(peersText, talk: "（我）讲话中…")
            audio.startCapture { [weak self] frame in self?.sendData(frame) }
        case "talk-start":
            currentTalkerId = json["id"] as? Int ?? -1
            publishPeers(peersText, talk: "\(json["name"] as? String ?? "") 讲话中…")
        case "talk-end":
            currentTalkerId = -1
            publishPeers(peersText, talk: "")
        case "talk-busy":
            publishPeers(peersText, talk: "信道占用：\(json["talker"] as? String ?? "")")
        default:
            break
        }
    }

    // MARK: PTT
    func pttDown() {
        guard ws != nil, !talking else { return }
        audio.prepare()
        sendJSON(["type": "talk-start"])
    }

    func pttUp() {
        guard talking else { return }
        talking = false
        audio.stopCapture()
        sendJSON(["type": "talk-end"])
        publishPeers(peersText, talk: "")
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        ws?.send(.string(text)) { _ in }
    }

    private func sendData(_ data: Data) {
        ws?.send(.data(data)) { _ in }
    }

    private func publishStatus(_ s: String) { DispatchQueue.main.async { self.status = s } }
    private func publishPeers(_ p: String, talk: String) {
        DispatchQueue.main.async { self.peersText = p; self.talkText = talk }
    }

    // MARK: UDP 广播（主机宣告）
    private func startBeacon(nick: String) {
        let payload: [String: Any] = [
            "app": "lan-walkie", "port": 8080,
            "ch": String(WalkieHost.sha256(currentPwd).prefix(6)).uppercased(),
            "name": "\(nick)-主机"
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        func sendOnce() {
            // NWConnection(host:port:using:) 不是可选初始化器
            let conn = NWConnection(host: "255.255.255.255", port: NWEndpoint.Port(rawValue: 56789)!, using: .udp)
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            conn.start(queue: .global())
        }
        sendOnce()
        beaconTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in sendOnce() }
    }

    private var currentPwd = ""
    func setPassword(_ pwd: String) { currentPwd = pwd }
}

// MARK: - 音频管线：16kHz PCM16 采集/播放
private final class AudioPipeline {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var accumulator = Data()
    private var captureCallback: ((Data) -> Void)?
    private var prepared = false

    func prepare() {
        guard !prepared else { return }
        configureSession()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try? engine.start()
        prepared = true
    }

    /// 必须配置音频会话，否则真机上既采不到音也放不出声
    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord,
                                 mode: .voiceChat,
                                 options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setPreferredSampleRate(16000)
        try? session.setPreferredIOBufferDuration(0.02)
        try? session.setActive(true)
    }

    func startCapture(_ callback: @escaping (Data) -> Void) {
        prepare()
        captureCallback = callback
        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        // 无麦克风权限时采样率为 0，直接返回，避免 installTap 崩溃
        guard inputFormat.sampleRate > 0, let conv = AVAudioConverter(from: inputFormat, to: format) else { return }
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self, let converter = self.converter,
                  let converted = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: 1024) else { return }
            var err: NSError?
            _ = converter.convert(to: converted, error: &err) { _, status in
                status.pointee = .haveData
                return buffer
            }
            guard let channel = converted.int16ChannelData else { return }
            let byteCount = Int(converted.frameLength) * 2
            guard byteCount > 0 else { return }
            self.accumulator.append(Data(bytes: channel, count: byteCount))
            while self.accumulator.count >= 1280 {
                let frame = Data(self.accumulator.prefix(1280))
                self.accumulator.removeFirst(1280)
                self.captureCallback?(frame)
            }
        }
        if !engine.isRunning { try? engine.start() }
    }

    func stopCapture() {
        engine.inputNode.removeTap(onBus: 0)
        captureCallback = nil
        accumulator.removeAll()
    }

    func play(_ data: Data) {
        prepare()
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        data.withUnsafeBytes { raw in
            if let dst = buffer.int16ChannelData?.pointee, let src = raw.baseAddress {
                memcpy(dst, src, data.count)
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }
}

// MARK: - UDP 发现（客户端）
private final class UDPDiscoverer {
    private var listener: NWListener?
    private let onFound: (String, String, String) -> Void

    static func ipString(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let addr):
            return "\(addr)"
        case .ipv6(let addr):
            return "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return nil
        }
    }

    init(onFound: @escaping (String, String, String) -> Void) { self.onFound = onFound }

    func start() {
        listener = try? NWListener(using: .udp, on: NWEndpoint.Port(rawValue: 56789)!)
        listener?.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data),
                      let json = obj as? [String: Any],
                      (json["app"] as? String) == "lan-walkie",
                      let name = json["name"] as? String,
                      let ch = json["ch"] as? String,
                      let ip = Self.ipString(connection.endpoint) else { return }
                self?.onFound(ip, name, ch)
                connection.cancel()
            }
        }
        listener?.start(queue: .global())
    }

    func stop() { listener?.cancel(); listener = nil }
}

// MARK: - 内嵌主机：轻量 WebSocket 服务端（同 Node 协议）
private final class WalkieHost {
    private var listener: NWListener?
    private let pwd: String
    private let nick: String
    private let lock = NSLock()
    private var clients: [Peer] = []
    private var talker: Peer?
    private var nextId = 0

    final class Peer {
        let conn: NWConnection
        var id = 0
        var name = "设备"
        var authed = false
        init(_ conn: NWConnection) { self.conn = conn }
    }

    init(pwd: String, nick: String) { self.pwd = pwd; self.nick = nick }

    static func sha256(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    func start() {
        listener = try? NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 8080)!)
        listener?.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener?.start(queue: .global())
    }

    func stop() {
        listener?.cancel(); listener = nil
        lock.lock(); let all = clients; clients.removeAll(); talker = nil; lock.unlock()
        all.forEach { $0.conn.cancel() }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .global())
        readHandshake(conn, Data())
    }

    private func readHandshake(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self = self, let d = data else { conn.cancel(); return }
            var all = buffer; all.append(d)
            guard let text = String(data: all, encoding: .utf8), text.contains("\r\n\r\n") else {
                self.readHandshake(conn, all); return
            }
            let lines = text.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            let html = Bundle.main.url(forResource: "index", withExtension: "html")
                .flatMap { try? String(contentsOf: $0) } ?? "<h1>walkie</h1>"
            if requestLine.hasPrefix("GET / ") {
                let body = html.data(using: .utf8)!
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".data(using: .utf8)! + body
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            let keyLine = lines.first { $0.lowercased().hasPrefix("sec-websocket-key:") } ?? ""
            let key = String(keyLine.split(separator: ":", maxSplits: 1).last ?? "")
                .trimmingCharacters(in: .whitespaces)
            let accept = Data(SHA256.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                self.frameLoop(conn, Data())
            })
        }
    }

    private func frameLoop(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self = self, let d = data else { conn.cancel(); return }
            var all = buffer; all.append(d)
            while let frame = Self.parseFrame(&all) {
                self.handle(frame, conn)
            }
            self.frameLoop(conn, all)
        }
    }

    // 解析客户端掩码帧
    private static func parseFrame(_ buf: inout Data) -> (opcode: UInt8, payload: Data)? {
        guard buf.count >= 2 else { return nil }
        let b0 = buf[0], b1 = buf[1]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var len = Int(b1 & 0x7F)
        var offset = 2
        if len == 126 {
            guard buf.count >= offset + 2 else { return nil }
            len = Int(buf[offset]) << 8 | Int(buf[offset + 1]); offset += 2
        } else if len == 127 {
            guard buf.count >= offset + 8 else { return nil }
            var v = 0
            for i in 0..<8 { v = (v << 8) | Int(buf[offset + i]) }
            len = v; offset += 8
        }
        let maskLen = masked ? 4 : 0
        guard buf.count >= offset + maskLen + len else { return nil }
        var payload = Data(buf[offset + maskLen ..< offset + maskLen + len])
        if masked {
            let key = [UInt8](buf[offset ..< offset + 4])
            for i in 0..<payload.count { payload[i] ^= key[i % 4] }
        }
        buf.removeSubrange(0 ..< offset + maskLen + len)
        return (opcode, payload)
    }

    private func sendFrame(_ text: String, to conn: NWConnection) {
        let body = Data(text.utf8)
        conn.send(content: Self.frame(opcode: 0x81, payload: body), completion: .contentProcessed { _ in })
    }

    private static func frame(opcode: UInt8, payload: Data) -> Data {
        var out = Data([opcode])
        if payload.count < 126 {
            out.append(UInt8(payload.count))
        } else if payload.count < 65536 {
            out.append(126); out.append(UInt8(payload.count >> 8)); out.append(UInt8(payload.count & 0xFF))
        } else {
            out.append(127)
            for i in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8(truncatingIfNeeded: payload.count >> i))
            }
        }
        out.append(payload)
        return out
    }

    // 调用方必须已持有 lock（避免 NSLock 重入死锁）
    private func peersJSONLocked() -> String {
        let arr = clients.map { ["id": $0.id, "name": $0.name] as [String: Any] }
        let obj: [String: Any] = ["type": "peers", "peers": arr]
        return (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func broadcast(_ text: String, exclude: Peer? = nil) {
        lock.lock(); let list = clients; lock.unlock()
        for p in list where p !== exclude { sendFrame(text, to: p.conn) }
    }

    private func handle(_ frame: (opcode: UInt8, payload: Data), _ conn: NWConnection) {
        lock.lock()
        var peer = clients.first { $0.conn === conn }
        if peer == nil {
            let p = Peer(conn); p.id = nextId; nextId += 1; clients.append(p); peer = p
        }
        guard let p = peer else { lock.unlock(); return }

        if frame.opcode == 0x2 { // binary
            if talker === p {
                let data = Self.frame(opcode: 0x2, payload: frame.payload)
                for c in clients where c !== p { c.conn.send(content: data, completion: .contentProcessed { _ in }) }
            }
            lock.unlock(); return
        }
        guard frame.opcode == 0x1,
              let obj = try? JSONSerialization.jsonObject(with: frame.payload),
              let json = obj as? [String: Any],
              let type = json["type"] as? String else { lock.unlock(); return }

        switch type {
        case "hello":
            guard let input = json["pwd"] as? String, Self.sha256(input) == Self.sha256(pwd) else {
                sendFrame("{\"type\":\"auth-failed\",\"reason\":\"频道口令错误\"}", to: conn)
                lock.unlock(); return
            }
            p.authed = true
            p.name = (json["name"] as? String ?? "设备").prefix(20).description
            let ch = String(Self.sha256(pwd).prefix(6)).uppercased()
            sendFrame("{\"type\":\"welcome\",\"id\":\(p.id),\"channel\":\"\(ch)\"}", to: conn)
            let msg = peersJSONLocked()
            for c in clients { sendFrame(msg, to: c.conn) }
        case "talk-start":
            guard p.authed else { break }
            if talker == nil {
                talker = p
                sendFrame("{\"type\":\"talk-granted\"}", to: conn)
                let msg = Self.frame(opcode: 0x1, payload: Data("{\"type\":\"talk-start\",\"id\":\(p.id),\"name\":\"\(p.name)\"}".utf8))
                for c in clients where c !== p { c.conn.send(content: msg, completion: .contentProcessed { _ in }) }
            } else {
                let name = talker?.name ?? "?"
                sendFrame("{\"type\":\"talk-busy\",\"talker\":\"\(name)\"}", to: conn)
            }
        case "talk-end":
            if talker === p {
                talker = nil
                let msg = Self.frame(opcode: 0x1, payload: Data("{\"type\":\"talk-end\",\"id\":\(p.id)}".utf8))
                for c in clients where c !== p { c.conn.send(content: msg, completion: .contentProcessed { _ in }) }
            }
        default:
            break
        }
        lock.unlock()
    }
}
