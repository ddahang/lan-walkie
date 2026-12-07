import Foundation
import AVFoundation
import Network
import CryptoKit

// MARK: - 主引擎：客户端连接、VOX 声控、音频收发、主机服务、UDP 发现（与安卓 v1.9 对齐）
final class WalkieEngine: ObservableObject {
    // MARK: 常量（与安卓一致：16kHz PCM16，40ms/帧）
    static let httpPort: UInt16 = 8080
    static let beaconPort: UInt16 = 56789
    static let frameBytes = 1280              // 640 样本 × 2 字节
    private let voxTriggerFrames = 3          // 连续 3 帧有声(120ms)才触发
    private let voxReleaseFrames = 15         // 连续 15 帧静音(600ms)释放话权
    private let voxRetrySilence = 25          // 未获授权静音 1s 复位重试
    private let voxPreMax = 6                 // 预缓冲 6 帧(240ms)补发首字

    struct DiscoveredChannel: Identifiable, Equatable {
        let ip: String
        let name: String
        let ch: String
        var id: String { ip }
    }

    // MARK: UI 状态
    @Published var status = "未连接"
    @Published var connected = false
    @Published var channelLine = "—"
    @Published var peersText = "在线设备：-"
    @Published var talkText = ""
    @Published var isHost = false
    @Published var addrText = "地址：—"
    @Published var discovered: [DiscoveredChannel] = []
    @Published var voxMode = false
    @Published var voxSensitivity = 1
    @Published var audioEnhance = true
    /// 口令失效时通知 UI 回到加入页重新输入（值为服务器 IP）
    @Published var reauthIp: String?

    // MARK: 内部状态（vox 相关被音频线程读写，必须持 stateLock）
    private let stateLock = NSLock()
    private var ws: URLSessionWebSocketTask?
    private var host: WalkieHost?
    private var beaconTimer: Timer?
    private var pingTimer: Timer?
    private var discoverer: UDPDiscoverer?
    private var audio = AudioPipeline()
    private var myId = 0
    private var talking = false
    private var currentTalkerId = -1
    private var pwd = ""
    private var nick = ""
    /// 基站自连重试计数（NWListener 刚 start 时端口可能还没就绪，直连会被 RST）
    private var hostRetry = 0

    // 频道号独立于口令（对齐 Android/PC v1.10.2+）：
    // 旧实现用 sha256(口令) 前 6 位，6 位纯数字口令可离线反推，等于公开口令；
    // 改为首次按当时口令派生一次并落盘，之后改口令不再影响频道号。
    private var channelCodeCache: String?
    private var channelCode: String {
        if let c = channelCodeCache { return c }
        let d = UserDefaults.standard
        if let saved = d.string(forKey: "channel_code"), !saved.isEmpty {
            channelCodeCache = saved
            return saved
        }
        let code = String(WalkieHost.sha256(pwd).prefix(6)).uppercased()
        d.set(code, forKey: "channel_code")
        channelCodeCache = code
        return code
    }

    private var channelName = ""
    private var connectedHost = ""
    private var closingByUser = false
    private var captureActive = false
    private var voxWantTalk = false
    private var voxVoiceFrames = 0
    private var voxSilenceFrames = 0
    private var voxPreBuf: [Data] = []

    init() {
        let d = UserDefaults.standard
        voxMode = d.bool(forKey: "vox_mode")
        voxSensitivity = min(max(d.object(forKey: "vox_sens") as? Int ?? 1, 0), 2)
        audioEnhance = d.object(forKey: "audio_enhance") as? Bool ?? true
    }

    // MARK: - 主机模式（对齐安卓 startHost）
    func startHost(pwd: String, nick: String, channelName: String) {
        stopSession()
        stateLock.lock()
        self.pwd = pwd; self.nick = nick; self.channelName = channelName
        closingByUser = false
        stateLock.unlock()
        DispatchQueue.main.async {
            self.isHost = true
            self.hostRetry = 0
            let ip = Self.lanIp()
            self.addrText = ip.map { "http://\($0):\(Self.httpPort)" } ?? "未连接 WiFi"
        }
        let h = WalkieHost(pwd: pwd, channelCode: channelCode)
        // 端口被占用 / 权限被拒 / 无 WiFi 时把原因显示出来，而不是静默停在“未连接”
        h.onStartFail = { [weak self] reason in
            guard let self = self else { return }
            self.publishStatus(reason)
            DispatchQueue.main.async { self.addrText = reason }
        }
        host = h
        h.start()
        startBeacon()
        connect(host: "127.0.0.1")
    }

    // MARK: - 加入模式（对齐安卓 connect）
    func join(host ip: String, pwd: String, nick: String) {
        stopSession()
        stateLock.lock()
        self.pwd = pwd; self.nick = nick
        connectedHost = ip
        closingByUser = false
        stateLock.unlock()
        DispatchQueue.main.async {
            self.isHost = false
            self.addrText = "服务器：\(ip)"
        }
        connect(host: ip)
    }

    /// 彻底停止（停止服务 / 退出频道）
    func stopSession() {
        closeWebSocket()
        host?.stop(); host = nil
        DispatchQueue.main.async { self.beaconTimer?.invalidate(); self.beaconTimer = nil }
        audio.stopCapture(); captureActive = false
        stateLock.lock()
        talking = false; currentTalkerId = -1
        voxWantTalk = false; voxVoiceFrames = 0; voxSilenceFrames = 0
        voxPreBuf.removeAll()
        stateLock.unlock()
        publishStatus("未连接")
        publishPeers("在线设备：-", talk: "")
        DispatchQueue.main.async {
            self.connected = false
            self.hostRetry = 0
            self.channelLine = "—"
        }
    }

    /// 普通断开（口令失效等），不提示连接失败
    private func disconnectInternal() {
        closeWebSocket()
        audio.stopCapture(); captureActive = false
        stateLock.lock()
        talking = false; currentTalkerId = -1
        voxWantTalk = false; voxVoiceFrames = 0; voxSilenceFrames = 0
        voxPreBuf.removeAll()
        stateLock.unlock()
        publishStatus("未连接")
        publishPeers("在线设备：-", talk: "")
        DispatchQueue.main.async { self.connected = false }
    }

    private func closeWebSocket() {
        stateLock.lock(); closingByUser = true; let task = ws; ws = nil; stateLock.unlock()
        task?.cancel(with: .normalClosure, reason: nil)
        // Timer invalidate 必须回到创建它的主线程
        DispatchQueue.main.async { self.pingTimer?.invalidate(); self.pingTimer = nil }
        // 500ms 后恢复错误上报，避免异步回调误报（对齐安卓）
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock(); self.closingByUser = false; self.stateLock.unlock()
        }
    }

    // MARK: - WebSocket 客户端
    private func connect(host h: String) {
        guard let url = URL(string: "ws://\(h):\(Self.httpPort)") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        stateLock.lock(); ws = task; stateLock.unlock()
        task.resume()
        sendJSON(["type": "hello", "name": nick, "pwd": pwd])
        publishStatus("连接中…")
        // 每 5s 心跳，防止空闲连接被中间设备断开（对齐安卓 pingInterval）
        DispatchQueue.main.async {
            self.pingTimer?.invalidate()
            self.pingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.ws?.sendPing(pongReceiveHandler: { _ in })
            }
        }
        receiveLoop()
    }

    private func receiveLoop() {
        stateLock.lock(); let task = ws; stateLock.unlock()
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text): self.handle(text)
                case .data(let data): self.audio.play(data)
                @unknown default: break
                }
                self.receiveLoop()
            case .failure:
                self.stateLock.lock(); let userClose = self.closingByUser; self.stateLock.unlock()
                if !userClose {
                    // 基站自连：监听端口可能尚未就绪（或被系统短暂拒绝），重试几次再判失败，
                    // 否则会出现“刚创建频道就自动退出、显示未连接”
                    if self.isHost, self.hostRetry < 6 {
                        self.hostRetry += 1
                        self.publishStatus("连接中…")
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { [weak self] in
                            guard let self = self else { return }
                            self.stateLock.lock(); let closed = self.closingByUser; self.stateLock.unlock()
                            if !closed { self.connect(host: "127.0.0.1") }
                        }
                        return
                    }
                    self.publishStatus("连接失败")
                    self.publishPeers("在线设备：-", talk: "")
                    DispatchQueue.main.async { self.connected = false }
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let json = obj as? [String: Any],
              let type = json["type"] as? String else { return }
        switch type {
        case "welcome":
            let my = json["id"] as? Int ?? 0
            let selfName = json["self"] as? String ?? nick
            let ch = json["channel"] as? String ?? ""
            stateLock.lock(); myId = my; stateLock.unlock()
            DispatchQueue.main.async {
                self.channelLine = "频道 \(ch) · 我：\(selfName)"
                self.connected = true
                self.status = "已连接"
                self.hostRetry = 0
            }
            // 声控模式连接后常开采集（对齐安卓 setConnected）
            stateLock.lock(); let vox = voxMode; stateLock.unlock()
            if vox { startCapture() }
        case "auth-failed":
            let reason = json["reason"] as? String ?? "频道口令错误"
            stateLock.lock(); let h = connectedHost; stateLock.unlock()
            if !h.isEmpty && h != "127.0.0.1" {
                UserDefaults.standard.removeObject(forKey: "pwd_\(h)")
            }
            publishStatus(reason)
            disconnectInternal()
            DispatchQueue.main.async { self.reauthIp = h.isEmpty ? nil : h }
        case "kicked":
            // 基站更换了口令，本机被踢出（对齐 PC / Android 前端的 kicked 处理）
            let reason = json["reason"] as? String ?? "默认口令已更换，请用新口令重新加入"
            stateLock.lock(); let hk = connectedHost; stateLock.unlock()
            if !hk.isEmpty && hk != "127.0.0.1" {
                UserDefaults.standard.removeObject(forKey: "pwd_\(hk)")
            }
            publishStatus(reason)
            DispatchQueue.main.async { self.showToast?(reason) }
            disconnectInternal()
            DispatchQueue.main.async { self.reauthIp = hk.isEmpty ? nil : hk }
        case "peers":
            let arr = (json["peers"] as? [[String: Any]]) ?? []
            stateLock.lock()
            let my = myId, cur = currentTalkerId
            stateLock.unlock()
            let names = arr.map { p -> String in
                let id = p["id"] as? Int ?? -1
                let name = p["name"] as? String ?? "?"
                if id == my { return "我（\(name)）" }
                if id == cur { return "📣\(name)" }
                return name
            }
            publishPeers("在线 \(arr.count) 台：" + names.joined(separator: "  "), talk: nil)
        case "talk-granted":
            stateLock.lock()
            talking = true
            let vox = voxMode
            let pre = vox ? voxPreBuf : []
            if vox { voxPreBuf.removeAll() }
            stateLock.unlock()
            if vox {
                // 声控：补发首字——把触发前的预缓冲一次性发出
                for f in pre { sendData(f) }
            } else {
                startCapture()
            }
            publishTalk(vox ? "🎤 声控发言中…" : "（我）讲话中…")
        case "talk-start":
            let id = json["id"] as? Int ?? -1
            let name = json["name"] as? String ?? ""
            stateLock.lock(); currentTalkerId = id; stateLock.unlock()
            publishTalk("📣 \(name) 讲话中…")
        case "talk-end":
            stateLock.lock(); currentTalkerId = -1; stateLock.unlock()
            publishTalk("")
        case "talk-busy":
            stateLock.lock(); voxWantTalk = false; stateLock.unlock()
            publishTalk("")
            DispatchQueue.main.async {
                self.talkText = ""
            }
            showToast?("信道占用：\(json["talker"] as? String ?? "") 正在讲话")
        default:
            break
        }
    }

    /// UI 注入的 toast 回调（主线程）
    var showToast: ((String) -> Void)?

    // MARK: - PTT / VOX
    /// PTT 按下（声控模式=长按强制说话）：申请话权
    func pttDown() {
        stateLock.lock()
        guard connected, !talking, !voxWantTalk else { stateLock.unlock(); return }
        voxWantTalk = true
        sendJSON(["type": "talk-start"])
        stateLock.unlock()
    }

    /// PTT 松开
    func pttUp() { stopTalk() }

    private func stopTalk() {
        stateLock.lock()
        if talking {
            talking = false
            sendJSON(["type": "talk-end"])
        }
        voxWantTalk = false
        voxSilenceFrames = 0; voxVoiceFrames = 0
        voxPreBuf.removeAll()
        let vox = voxMode
        stateLock.unlock()
        if !vox { audio.stopCapture(); captureActive = false } // PTT 模式释放采集；声控常开不释放
        publishTalk("")
    }

    /// 切换声控/按住模式（主线程调用，对齐安卓 btnMode）
    func setVoxMode(_ on: Bool) {
        stopTalk()
        audio.stopCapture(); captureActive = false
        stateLock.lock()
        voxMode = on
        voxWantTalk = false; voxSilenceFrames = 0; voxVoiceFrames = 0
        voxPreBuf.removeAll()
        stateLock.unlock()
        UserDefaults.standard.set(on, forKey: "vox_mode")
        if on && connected { startCapture() } // 切到声控：常开采集
    }

    func setVoxSensitivity(_ s: Int) {
        stateLock.lock(); voxSensitivity = min(max(s, 0), 2); stateLock.unlock()
        UserDefaults.standard.set(voxSensitivity, forKey: "vox_sens")
    }

    func setAudioEnhance(_ on: Bool) {
        audioEnhance = on
        UserDefaults.standard.set(on, forKey: "audio_enhance")
        audio.setEnhance(on)
    }

    /// 音频线程每 40ms 回调一帧（PCM16 16kHz mono）
    private func onCapturedFrame(_ frame: Data) {
        stateLock.lock()
        let vox = voxMode
        if !vox {
            if talking { sendData(frame) } // PTT：拿到话权就原样转发
            stateLock.unlock(); return
        }
        // ---- 声控 VAD：本帧能量（RMS）----
        let rms = Self.rms16(frame)
        let loud = rms > Self.voxThreshold(voxSensitivity)
        if loud { voxVoiceFrames += 1; voxSilenceFrames = 0 } else { voxSilenceFrames += 1; voxVoiceFrames = 0 }
        voxPreBuf.append(frame)
        if voxPreBuf.count > voxPreMax { voxPreBuf.removeFirst(voxPreBuf.count - voxPreMax) }
        if talking {
            sendData(frame)
            if voxSilenceFrames >= voxReleaseFrames {
                talking = false
                voxWantTalk = false
                voxSilenceFrames = 0
                sendJSON(["type": "talk-end"])
                publishTalk("")
            }
        } else if voxWantTalk {
            // 已申请等待授权期间也转发（减少首字延迟）；杂音帧由服务端仲裁拦截
            sendData(frame)
            if voxSilenceFrames >= voxRetrySilence { voxWantTalk = false }
        } else if currentTalkerId < 0 && voxVoiceFrames >= voxTriggerFrames {
            voxWantTalk = true
            sendJSON(["type": "talk-start"])
        }
        stateLock.unlock()
    }

    /// 灵敏度档位对应的 RMS 阈值（PCM16 幅值 0~32767）
    static func voxThreshold(_ sens: Int) -> Double {
        switch sens {
        case 0: return 900   // 低灵敏：安静环境，需较大声
        case 2: return 260   // 高灵敏：嘈杂/外放，轻声也触发
        default: return 500  // 中：推荐
        }
    }

    static func rms16(_ data: Data) -> Double {
        let n = data.count / 2
        guard n > 0 else { return 0 }
        var sum = 0.0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<n {
                let v = Int16(bitPattern: UInt16(raw[i * 2 + 1]) << 8 | UInt16(raw[i * 2]))
                let d = Double(v)
                sum += d * d
            }
        }
        return (sum / Double(n)).squareRoot()
    }

    // MARK: - 采集启停
    private func startCapture() {
        guard !captureActive else { return }
        captureActive = true
        audio.startCapture { [weak self] frame in
            self?.onCapturedFrame(frame)
        }
    }

    // MARK: - UDP 发现（加入页用，页面级生命周期）
    func startDiscovering() {
        guard discoverer == nil else { return }
        discoverer = UDPDiscoverer { [weak self] ip, name, ch in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if !self.discovered.contains(where: { $0.ip == ip }) {
                    self.discovered.append(DiscoveredChannel(ip: ip, name: name, ch: ch))
                }
            }
        }
        discoverer?.start()
    }

    func stopDiscovering() { discoverer?.stop(); discoverer = nil }
    func resetDiscovery() { DispatchQueue.main.async { self.discovered = [] } }

    // MARK: - UDP 广播信标（主机宣告）
    private func startBeacon() {
        let payload: [String: Any] = [
            "app": "lan-walkie",
            "port": Int(Self.httpPort),
            "ch": channelCode,
            "name": channelName.isEmpty ? "\(nick)的频道" : channelName,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        func sendOnce() {
            let conn = NWConnection(host: "255.255.255.255", port: NWEndpoint.Port(rawValue: Self.beaconPort)!, using: .udp)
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

    // MARK: - 发送
    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        ws?.send(.string(text)) { _ in }
    }

    private func sendData(_ data: Data) {
        ws?.send(.data(data)) { _ in }
    }

    private func publishStatus(_ s: String) { DispatchQueue.main.async { self.status = s } }
    private func publishTalk(_ t: String) { DispatchQueue.main.async { self.talkText = t } }
    private func publishPeers(_ p: String, talk: String?) {
        DispatchQueue.main.async {
            self.peersText = p
            if let t = talk { self.talkText = t }
        }
    }

    // MARK: - 本机局域网 IPv4（只取 WiFi / 热点网卡，排除蜂窝与 VPN 隧道）
    /// v1.10.1 修复：旧实现是「遍历所有网卡，第一个命中 192.168./10./172. 前缀的就返回」，
    /// 不判断网卡名、不判断网卡状态。而 iOS 的 getifaddrs 返回顺序并不固定：
    ///   - pdp_ip0（蜂窝）常拿到 10.x.x.x
    ///   - utun0/utun1（代理、VPN 类 App 的隧道）常拿到 10.x.x.x / 172.16.x.x
    /// 只要它们排到 en0 前面，创建频道页显示的就不是 WiFi 地址。
    /// 现在改为：只保留 IFF_UP 的物理网卡，按网卡名打分，en0（WiFi / 个人热点）优先级最高。
    static func lanIp() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }

        var best: (score: Int, ip: String)?
        var ptr = ifaddr
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let ifa = p.pointee

            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }

            // 网卡必须 UP；这里不强制 IFF_RUNNING —— iOS 省电时它会短暂不置位，
            // 反而容易误判成「未连接 WiFi」。断网后系统本身会摘掉地址，不需要靠 RUNNING 兜底。
            let flags = Int32(bitPattern: ifa.ifa_flags)
            guard (flags & IFF_UP) != 0 else { continue }

            let name = String(cString: ifa.ifa_name)
            // 排除：回环 / 蜂窝(pdp_ip) / VPN 隧道(utun, ipsec) / AirDrop 临时口(awdl, llw) / 老热点口(ap0)
            if name == "lo0" || name.hasPrefix("pdp_ip") || name.hasPrefix("utun")
                || name.hasPrefix("ipsec") || name.hasPrefix("awdl") || name.hasPrefix("llw")
                || name == "ap0" { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostBuf)
            guard isPrivateIPv4(ip) else { continue }

            let score: Int
            if name == "en0" {
                score = 100                                  // WiFi，iPhone 开个人热点时也是 en0
            } else if name.hasPrefix("en") {
                score = 80                                   // 其他物理网口（USB 网卡等）
            } else if name == "bridge0" || name.hasPrefix("ap1") {
                score = 60                                   // 热点桥接
            } else {
                score = 40
            }
            if best == nil || score > best!.score { best = (score, ip) }
        }
        return best?.ip
    }

    /// 是否 RFC1918 私有地址：10/8、172.16–172.31、192.168/16
    /// （旧实现用 "172." 前缀判断，会把 172.32+ 的公网地址也算进来）
    private static func isPrivateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        default: return false
        }
    }
}

// MARK: - 音频管线：16kHz PCM16 采集（VAD 帧回调）/ 播放（可选缓冲防堆积）
// 闪退修复（iOS 16 真机）：
//  1) prepare() 幂等化：WebSocket 接收线程 play() 与音频线程 startCapture() 会并发进入，
//     原实现无锁，engine.attach(player) 执行两次 → AVAudioEngine 抛 ObjC 异常（try? 抓不住）→ 秒退。
//  2) 采集 installTap 同样不能指定 16kHz：inputNode 硬件格式（iPhone 14=48kHz Float32）
//     与播放侧对称，传 nil 跟随硬件，再用自实现连续重采样降到 16kHz Int16（v1.9.4）。
//     v1.9.1 误以为系统会自动重采样而硬编码 16kHz，导致说话/声控时崩溃。
//  3) tap 安装状态用标志位，未安装时不再 removeTap（iOS 16 上会抛异常）。
//  4) accumulator 加锁，避免音频线程 append 与主线程 stopCapture 并发导致堆损坏。
private final class AudioPipeline {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private let engineLock = NSLock()          // 保护 prepare / startCapture / play 对 engine 的配置
    private let accLock = NSLock()             // 保护 accumulator
    private var accumulator = Data()
    private var captureCallback: ((Data) -> Void)?
    private var prepared = false
    private var tapInstalled = false
    private var enhance = UserDefaults.standard.object(forKey: "audio_enhance") as? Bool ?? true
    private let pendingLock = NSLock()
    private var pendingFrames = 0
    // 播放侧：player 输出格式必须跟随引擎/硬件（iPhone 14 实际 48kHz），
    // 协议帧是 16kHz，播放前需经 playConverter 转换；connect 时指定 16kHz 会抛 AVAE 异常(SIGABRT)
    private var playerFormat: AVAudioFormat?
    private var playConverter: AVAudioConverter?
    // v1.9.4 采集侧重采样状态：替代 AVAudioConverter，滤波/相位跨 buffer 连续，杜绝边界脉冲（刺啦音）
    private var resampleGlobalIdx: Int = 0       // 已处理的硬件样本总数
    private var nextOutPos: Double = 0           // 下一个 16k 输出在硬件时间轴上的位置
    private var lastFiltered: Float = 0          // 上一个低通输出（插值用）
    private var lpZ1: Float = 0                  // 一阶低通 z-1
    private var lpZ2: Float = 0                  // 一阶低通 z-2（级联二阶抗混叠）

    func setEnhance(_ on: Bool) {
        enhance = on
        // v1.9.3 刺啦音修复：不再用 .voiceChat（其 AGC 在安静环境把麦克风底噪放大成"刺啦"声）。
        // 固定 .default 模式，关闭自动增益，采集到的 PCM 更干净。setMode 需在 session 激活后调用。
        try? AVAudioSession.sharedInstance().setMode(.default)
    }

    /// 幂等初始化：确保 attach / connect / start 全局只执行一次
    func prepare() {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard !prepared else { return }
        configureSession()
        engine.attach(player)
        // 关键修复：connect 不能指定 16kHz format。AVAudioPlayerNode 的输出格式必须与硬件一致
        // （iPhone 14 实际 48kHz），强行指定 16kHz 会在 SetOutputFormat 抛 ObjC 异常 → SIGABRT，
        // try?/do-catch 都抓不住。传 nil 让系统用硬件格式，播放时再把 16kHz 帧转换过去。
        engine.connect(player, to: engine.mainMixerNode, format: nil)
        playerFormat = player.outputFormat(forBus: 0)
        if let pf = playerFormat, abs(pf.sampleRate - 16000) > 1 {
            playConverter = AVAudioConverter(from: format, to: pf)
        }
        // v1.9.4：采集侧不再用 AVAudioConverter——它每次 inputBlock 只喂一个 tap buffer 就 .noDataNow，
        // 重采样滤波器在边界被 flush，产生周期性脉冲（刺啦音）。改为自实现连续重采样，状态见属性区。
        if !engine.isRunning {
            do { try engine.start() } catch { /* 保持 prepared，避免重复 attach */ }
        }
        prepared = true
    }

    /// 必须配置音频会话，否则真机上既采不到音也放不出声
    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // voiceChat + defaultToSpeaker 在部分 iOS 16 机型上 setCategory 会失败 → 降级到 .default 模式
        // v1.9.3：固定 .default 模式，关闭 voiceChat 的 AGC（安静时底噪被放大成刺啦声的主因）
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetooth])
        } catch {
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        }
        // 去掉 setPreferredSampleRate(16000)：iPhone 硬件实际 48kHz，强设不生效反而干扰重采样路径
        try? session.setPreferredIOBufferDuration(0.02)
        try? session.setActive(true)
    }

    func startCapture(_ callback: @escaping (Data) -> Void) {
        prepare()
        engineLock.lock()
        defer { engineLock.unlock() }
        captureCallback = callback
        let input = engine.inputNode
        // 关键修复：installTap 不能硬编码 16kHz。inputNode 硬件格式（iPhone 14=48kHz Float32），
        // 强行指定 16kHz Int16 会在 CreateRecordingTap → SetOutputFormat 抛 ObjC 异常 → SIGABRT（try? 抓不住）。
        // 传 nil 跟随硬件格式，回调里再用自实现连续重采样降到 16kHz Int16（v1.9.4）。
        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                self?.handleCaptured(buffer)
            }
            tapInstalled = true
        }
        if !engine.isRunning { try? engine.start() }
    }

    /// 采集回调：把硬件格式音频降到 16kHz Int16，再切成 1280 字节帧
    /// v1.9.4 采集回调：自实现连续重采样（硬件 48k Float32 → 16k Int16），状态跨 buffer 保留
    private func handleCaptured(_ buffer: AVAudioPCMBuffer) {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        let inRate = buffer.format.sampleRate
        guard inRate > 0 else { return }
        let ratio = inRate / 16000.0

        // 取输入样本为 Float（硬件通常 48kHz Float32，兼容 Int16）
        var samples = [Float](repeating: 0, count: n)
        if let ch = buffer.floatChannelData?.pointee {
            for k in 0..<n { samples[k] = ch[k] }
        } else if let ch = buffer.int16ChannelData?.pointee {
            for k in 0..<n { samples[k] = Float(ch[k]) / 32768.0 }
        } else {
            return
        }

        // 二阶级联一阶低通做抗混叠（截止约 6kHz），滤波器状态跨 buffer 连续
        let fc = min(6000.0, inRate * 0.13)
        let a = Float(1.0 - exp(-2.0 * Double.pi * fc / inRate))
        let inv = 1.0 - a

        var out = [Int16]()
        out.reserveCapacity(Int(Double(n) / ratio) + 4)
        for k in 0..<n {
            lpZ1 = a * samples[k] + inv * lpZ1
            lpZ2 = a * lpZ1 + inv * lpZ2
            let filtered = lpZ2
            let g = resampleGlobalIdx
            // 相位累加：输出点落在输入时间轴 nextOutPos，用相邻两样本线性插值
            while nextOutPos <= Double(g) {
                let t = Float(nextOutPos - Double(g - 1))
                let y = lastFiltered + t * (filtered - lastFiltered)
                let ci = Int32(round(y * 32767.0))
                out.append(Int16(max(-32768, min(32767, ci))))
                nextOutPos += ratio
            }
            lastFiltered = filtered
            resampleGlobalIdx += 1
        }
        guard !out.isEmpty else { return }

        // 转字节流并切 1280 字节帧（16kHz Int16 / 40ms），噪声门沿用
        out.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return }
            let pcm = Data(bytes: base, count: out.count * 2)
            accLock.lock()
            accumulator.append(pcm)
            var frames: [Data] = []
            while accumulator.count >= WalkieEngine.frameBytes {
                frames.append(Data(accumulator.prefix(WalkieEngine.frameBytes)))
                accumulator.removeFirst(WalkieEngine.frameBytes)
            }
            accLock.unlock()
            for frame in frames {
                if enhance && WalkieEngine.rms16(frame) < 100 {
                    captureCallback?(Data(repeating: 0, count: frame.count))
                } else {
                    captureCallback?(frame)
                }
            }
        }
    }

    func stopCapture() {
        engineLock.lock()
        defer { engineLock.unlock() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        captureCallback = nil
        accLock.lock(); accumulator.removeAll(); accLock.unlock()
    }

    func play(_ data: Data) {
        prepare()
        engineLock.lock()
        let pf = playerFormat
        let conv = playConverter
        engineLock.unlock()
        guard let pf = pf else { return }
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0 else { return }

        // 增强模式：排队积压超过 ~1.2s（30 帧）丢弃新帧，防止延迟越播越大
        pendingLock.lock()
        if enhance && pendingFrames > 30 { pendingLock.unlock(); return }
        pendingLock.unlock()

        // 源缓冲：协议 16kHz / Int16 / mono
        guard let src = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        src.frameLength = frames
        data.withUnsafeBytes { raw in
            if let dst = src.int16ChannelData?.pointee, let base = raw.baseAddress {
                memcpy(dst, base, data.count)
            }
        }

        // 目标缓冲：player 实际硬件格式（通常 48kHz）。按其采样率换算帧数。
        let ratio = pf.sampleRate / format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(frames) * ratio)) + 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: outFrames) else { return }

        if let conv = conv {
            var err: NSError?
            var consumed = false
            conv.convert(to: buffer, error: &err) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return src
            }
            if err != nil { return }
        } else {
            // 采样率恰好一致：直接按目标格式拷贝
            buffer.frameLength = frames
            data.withUnsafeBytes { raw in
                if let dst = buffer.int16ChannelData?.pointee, let base = raw.baseAddress {
                    memcpy(dst, base, min(data.count, Int(frames) * 2))
                }
            }
            if buffer.format != format { return } // 位深/声道不同且无转换器，放弃本帧避免杂音
        }
        guard buffer.frameLength > 0 else { return }

        pendingLock.lock(); pendingFrames += 1; pendingLock.unlock()
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self = self else { return }
            self.pendingLock.lock(); self.pendingFrames -= 1; self.pendingLock.unlock()
        }
        if !player.isPlaying { player.play() }
    }
}

// MARK: - UDP 发现（客户端，监听 56789 广播）
private final class UDPDiscoverer {
    private var listener: NWListener?
    private let onFound: (String, String, String) -> Void

    static func ipString(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let addr): return "\(addr)"
        case .ipv6(let addr): return "\(addr)"
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    init(onFound: @escaping (String, String, String) -> Void) { self.onFound = onFound }

    func start() {
        listener = try? NWListener(using: .udp, on: NWEndpoint.Port(rawValue: WalkieEngine.beaconPort)!)
        listener?.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                defer { connection.cancel() }
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data),
                      let json = obj as? [String: Any],
                      (json["app"] as? String) == "lan-walkie",
                      let ip = Self.ipString(connection.endpoint) else { return }
                let name = json["name"] as? String ?? "未命名频道"
                let ch = json["ch"] as? String ?? ""
                self?.onFound(ip, name, ch)
            }
        }
        listener?.start(queue: .global())
    }

    func stop() { listener?.cancel(); listener = nil }
}

// MARK: - 内嵌主机：轻量 WebSocket 服务端（同安卓/PC 协议）+ 网页托管
private final class WalkieHost {
    private var listener: NWListener?
    private let pwd: String
    private let channelCode: String
    private let lock = NSLock()
    private var clients: [Peer] = []
    private var talker: Peer?
    private var nextId = 0

    // 口令失败限速（对齐 Android v1.10.2+ / PC）：同来源 IP 累计 5 次 → 冷却 15 秒，回环豁免
    private struct AuthRec {
        var count = 0
        var blockedUntil: TimeInterval = 0
    }
    private var authFails: [String: AuthRec] = [:]
    private static let authMaxFail = 5
    private static let authCooldown: TimeInterval = 15

    final class Peer {
        let conn: NWConnection
        var id = 0
        var name = "设备"
        var authed = false
        init(_ conn: NWConnection) { self.conn = conn }
    }

    init(pwd: String, channelCode: String) {
        self.pwd = pwd
        self.channelCode = channelCode
    }

    static func sha256(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - 口令失败限速（对齐 Android / PC）

    /// 取连接来源 IP（用于按来源累计失败次数）
    private static func remoteIp(_ conn: NWConnection) -> String {
        switch conn.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let a): return "\(a)"
            case .ipv6(let a): return "\(a)"
            case .name(let n, _): return n
            @unknown default: return ""
            }
        default:
            return ""
        }
    }

    /// 回环地址豁免：否则「用本机口令连接自己」试几次会把自己锁死
    private static func isLoopback(_ ip: String) -> Bool {
        if ip.isEmpty { return true }
        let s = ip.lowercased()
        return s == "127.0.0.1" || s == "localhost" || s == "::1"
            || s == "0:0:0:0:0:0:0:1" || s.hasPrefix("127.")
    }

    /// 仍在冷却则返回剩余秒数，否则 0
    private func blockedSeconds(_ ip: String) -> Int {
        if Self.isLoopback(ip) { return 0 }
        guard let rec = authFails[ip] else { return 0 }
        let now = Date().timeIntervalSince1970
        guard rec.blockedUntil > now else { return 0 }
        return max(1, Int((rec.blockedUntil - now).rounded(.up)))
    }

    /// 记一次失败，返回应答文案
    private func noteAuthFail(_ ip: String) -> String {
        if Self.isLoopback(ip) { return "频道口令错误" }
        let now = Date().timeIntervalSince1970
        var rec = authFails[ip] ?? AuthRec()
        if rec.blockedUntil != 0 {
            if rec.blockedUntil > now {
                return "口令错误次数过多，请 \(max(1, Int((rec.blockedUntil - now).rounded(.up)))) 秒后再试"
            }
            rec.blockedUntil = 0
            rec.count = 0
        }
        rec.count += 1
        if rec.count >= Self.authMaxFail {
            rec.count = 0
            rec.blockedUntil = now + Self.authCooldown
            authFails[ip] = rec
            return "口令错误次数过多，请 \(Int(Self.authCooldown)) 秒后再试"
        }
        authFails[ip] = rec
        return "频道口令错误（还可试 \(Self.authMaxFail - rec.count) 次）"
    }

    private func clearAuthFail(_ ip: String) {
        if !Self.isLoopback(ip) { authFails.removeValue(forKey: ip) }
    }

    /// 启动失败回调（端口被占用 / 权限被拒 / WiFi 未连接等），把原因显示到状态栏，不再静默失败
    var onStartFail: ((String) -> Void)?

    func start() {
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: WalkieEngine.httpPort)!)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let err) = st {
                    self?.onStartFail?("基站启动失败：\(err.localizedDescription)")
                    self?.listener?.cancel()
                    self?.listener = nil
                }
            }
            listener = l
            l.start(queue: .global())
        } catch {
            onStartFail?("基站启动失败：\(error.localizedDescription)")
        }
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

    private static let wsMagic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// 简易 HTTP 响应（错误页/404），发完即关
    private func sendPlain(_ conn: NWConnection, _ code: Int, _ text: String) {
        let body = Data(text.utf8)
        let reason = code == 200 ? "OK" : (code == 404 ? "Not Found" : "Bad Request")
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func readHandshake(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self = self, let d = data else { conn.cancel(); return }
            var all = buffer; all.append(d)
            if all.count > 16384 { self.sendPlain(conn, 400, "请求头过大"); return } // 防止半包无限累积

            // 按字节切分头部与剩余数据：\r\n\r\n 之后若是 WebSocket 帧，不能丢
            let sep = Data([13, 10, 13, 10])
            guard let range = all.range(of: sep) else { self.readHandshake(conn, all); return }
            let headData = all.subdata(in: all.startIndex ..< range.lowerBound)
            let rest = all.subdata(in: range.upperBound ..< all.endIndex)

            let text = String(data: headData, encoding: .utf8) ?? ""
            let lines = text.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            let lower = text.lowercased()

            // ① WebSocket 升级：必须靠 Upgrade 头判定。手写客户端/浏览器的请求行同样是 "GET / HTTP/1.1"，
            //    早先按 "GET / " 前缀分流会把握手当成网页请求，回 200 并断链（iOS 无法创建频道、别人也连不上）
            if lower.contains("upgrade: websocket") {
                guard let keyLine = lines.first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) else {
                    self.sendPlain(conn, 400, "缺少 Sec-WebSocket-Key"); return
                }
                let key = String(keyLine.dropFirst("sec-websocket-key:".count))
                    .trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { self.sendPlain(conn, 400, "Sec-WebSocket-Key 为空"); return }
                // 协议规定用 SHA-1 摘要（不是 SHA-256），否则客户端校验 Accept 失败直接断开
                let accept = Data(Insecure.SHA1.hash(data: Data((key + Self.wsMagic).utf8)))
                    .base64EncodedString()
                let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                    self.frameLoop(conn, rest)   // ← 同段到达的首帧（如 hello）一并交给帧循环
                })
                return
            }

            // ② 普通网页请求：返回 index.html（注入真实版本号）
            let parts = requestLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            if path == "/" || path == "/index.html" || path.hasPrefix("/?") {
                let html = Bundle.main.url(forResource: "index", withExtension: "html")
                    .flatMap { try? String(contentsOf: $0) } ?? "<h1>walkie</h1>"
                let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
                let page = html.replacingOccurrences(of: "V__APP_VERSION__", with: "V" + ver)
                let body = page.data(using: .utf8)!
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".data(using: .utf8)! + body
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            // ③ 其他路径
            self.sendPlain(conn, 404, "not found")
        }
    }

    private func frameLoop(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self = self, let d = data else { self?.dropPeer(conn); conn.cancel(); return }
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
        let b0 = buf[buf.startIndex], b1 = buf[buf.startIndex + 1]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var len = Int(b1 & 0x7F)
        var offset = 2
        if len == 126 {
            guard buf.count >= offset + 2 else { return nil }
            len = Int(buf[buf.startIndex + offset]) << 8 | Int(buf[buf.startIndex + offset + 1]); offset += 2
        } else if len == 127 {
            guard buf.count >= offset + 8 else { return nil }
            var v = 0
            for i in 0..<8 { v = (v << 8) | Int(buf[buf.startIndex + offset + i]) }
            len = v; offset += 8
        }
        let maskLen = masked ? 4 : 0
        guard buf.count >= offset + maskLen + len else { return nil }
        var payload = Data(buf[(buf.startIndex + offset + maskLen) ..< (buf.startIndex + offset + maskLen + len)])
        if masked {
            let key = [UInt8](buf[(buf.startIndex + offset) ..< (buf.startIndex + offset + 4)])
            for i in 0..<payload.count { payload[i] ^= key[i % 4] }
        }
        buf.removeSubrange(buf.startIndex ..< buf.startIndex + offset + maskLen + len)
        return (opcode, payload)
    }

    private func sendJSON(_ obj: [String: Any], to conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        conn.send(content: Self.frame(opcode: 0x1, payload: data), completion: .contentProcessed { _ in })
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

    // 调用方必须已持有 lock
    private func peersObjLocked() -> [String: Any] {
        let arr = clients.map { ["id": $0.id, "name": $0.name] as [String: Any] }
        return ["type": "peers", "peers": arr]
    }

    private func broadcastJSON(_ obj: [String: Any], exclude: Peer? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        lock.lock(); let list = clients; lock.unlock()
        for p in list where p !== exclude {
            p.conn.send(content: Self.frame(opcode: 0x1, payload: data), completion: .contentProcessed { _ in })
        }
    }

    /// 调用方必须已持有 lock。
    /// NSLock 不可重入——handle() 里若调用 broadcastJSON()，会在第一次有人按说话时把整个基站锁死
    /// （所有人卡住、状态不再更新、连退出都要等锁），这是 v1.10.4 的严重缺陷，故单独提供已持锁版本。
    private func broadcastLocked(_ obj: [String: Any], exclude: Peer? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        for p in clients where p !== exclude {
            p.conn.send(content: Self.frame(opcode: 0x1, payload: data), completion: .contentProcessed { _ in })
        }
    }

    /// 连接断开/收到 close：把该 Peer 从在线列表移除并同步给其余人（否则会留下“幽灵在线设备”）
    private func dropPeer(_ conn: NWConnection) {
        lock.lock()
        guard let p = clients.first(where: { $0.conn === conn }) else { lock.unlock(); return }
        clients.removeAll { $0 === p }
        if talker === p {
            talker = nil
            broadcastLocked(["type": "talk-end", "id": p.id])
        }
        let msg = peersObjLocked()
        for c in clients { sendJSON(msg, to: c.conn) }
        lock.unlock()
    }

    private func handle(_ frame: (opcode: UInt8, payload: Data), _ conn: NWConnection) {
        // 控制帧先处理，且不登记为在线设备
        if frame.opcode == 0x9 { // ping → 原样回 pong，否则客户端心跳超时会判连接失效
            conn.send(content: Self.frame(opcode: 0xA, payload: frame.payload), completion: .contentProcessed { _ in })
            return
        }
        if frame.opcode == 0x8 { // close → 摘掉在线设备、回 close 后断开
            let ok = Data([0x03, 0xE8]) // 1000 normal closure
            conn.send(content: Self.frame(opcode: 0x8, payload: ok), completion: .contentProcessed { _ in conn.cancel() })
            dropPeer(conn)
            return
        }

        lock.lock()
        var peer = clients.first { $0.conn === conn }
        if peer == nil {
            let p = Peer(conn); p.id = nextId; nextId += 1; clients.append(p); peer = p
        }
        guard let p = peer else { lock.unlock(); return }

        if frame.opcode == 0x2 { // binary 音频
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
            let ip = Self.remoteIp(conn)
            let wait = blockedSeconds(ip)
            if wait > 0 {
                sendJSON(["type": "auth-failed", "reason": "口令错误次数过多，请 \(wait) 秒后再试"], to: conn)
                lock.unlock(); return
            }
            guard let input = json["pwd"] as? String, WalkieHost.sha256(input) == WalkieHost.sha256(pwd) else {
                sendJSON(["type": "auth-failed", "reason": noteAuthFail(ip)], to: conn)
                lock.unlock(); return
            }
            clearAuthFail(ip)
            p.authed = true
            p.name = (json["name"] as? String ?? "设备").prefix(20).description
            sendJSON(["type": "welcome", "id": p.id, "self": p.name, "channel": channelCode], to: conn)
            let msg = peersObjLocked()
            for c in clients { sendJSON(msg, to: c.conn) }
        case "talk-start":
            guard p.authed else { break }
            if talker == nil {
                talker = p
                sendJSON(["type": "talk-granted"], to: conn)
                broadcastLocked(["type": "talk-start", "id": p.id, "name": p.name], exclude: p)
            } else {
                sendJSON(["type": "talk-busy", "talker": talker?.name ?? "?"], to: conn)
            }
        case "talk-end":
            if talker === p {
                talker = nil
                broadcastLocked(["type": "talk-end", "id": p.id])
            }
        default:
            break
        }
        lock.unlock()
    }
}
