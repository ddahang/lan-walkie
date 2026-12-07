import Foundation
import Darwin

/// 跨网段轮询搜索（与安卓 SubnetScanner 保持一致）
///
/// 用途：UDP 广播只覆盖同网段，公司多部门/不同网段时靠「逐个试 8080 端口」找到基站。
/// 分批策略：按常用程度分三批轮询，批次之间留 400ms 间隔，避免一次性海量探测被防火墙当作端口扫描。
enum SubnetScanner {

    static let port: UInt16 = 8080
    static let timeoutMS: Int32 = 350          // 单个连接超时
    static let batchGap: TimeInterval = 0.4    // 批次间隔

    /// 三批网段（前三段前缀），顺序与安卓完全一致
    static let batches: [[String]] = [
        ["192.168.1", "192.168.0", "192.168.31", "192.168.3",
         "192.168.50", "192.168.2", "192.168.10", "10.0.0"],
        ["192.168.100", "192.168.101", "192.168.8", "192.168.68",
         "192.168.124", "192.168.110"],
        ["192.168.11", "192.168.86", "192.168.88", "192.168.178",
         "192.168.254", "172.16.1"],
    ]

    /// 外部停止信号（线程安全）
    final class Stop {
        private let lock = NSLock()
        private var flag = false
        var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return flag
        }
        func stop() {
            lock.lock(); flag = true; lock.unlock()
        }
    }

    // MARK: - 扫描主流程

    /// 扫描网段；每发现一个可连接 IP 就回调 onFound（在调用线程上串行回调）。
    /// - Parameters:
    ///   - subnets: 网段前缀（如 "192.168.1"）；为空时使用默认三批
    ///   - preferred: 优先探测的具体 IP（已记住的基站）
    ///   - onFound: 返回 true 表示提前停止扫描
    /// - Returns: 所有可连接 IP（按发现顺序）
    @discardableResult
    static func scan(subnets: [String],
                     preferred: [String] = [],
                     stop: Stop,
                     onFound: (String) -> Bool) -> [String] {

        var result: [String] = []
        var seen = Set<String>()

        // 1) 先探测已记住的基站 IP（更快命中）
        for ip in preferred {
            if stop.isStopped { return result }
            if !probeOne(ip) { continue }
            if seen.contains(ip) { continue }
            seen.insert(ip)
            result.append(ip)
            if onFound(ip) { stop.stop(); return result }
        }

        // 2) 分批轮询
        let plan: [[String]] = subnets.isEmpty ? batches : [subnets]
        for (bi, batch) in plan.enumerated() {
            if stop.isStopped { break }
            if bi > 0 { Thread.sleep(forTimeInterval: batchGap) }
            for raw in batch {
                if stop.isStopped { return result }
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if s.isEmpty { continue }
                for ip in probeBatch(s) {
                    if stop.isStopped { return result }
                    if seen.contains(ip) { continue }
                    seen.insert(ip)
                    result.append(ip)
                    if onFound(ip) { stop.stop(); return result }
                }
            }
        }
        return result
    }

    // MARK: - 端口探测

    /// 批量探测 `prefix.1` ~ `prefix.255` 的 8080 端口（非阻塞 connect + 单次 poll，速度快且不占线程）
    static func probeBatch(_ prefix: String, timeoutMS: Int32 = SubnetScanner.timeoutMS) -> [String] {
        var fds: [Int32] = []
        var ips: [String] = []
        var hits: [String] = []

        for i in 1...255 {
            let ip = "\(prefix).\(i)"
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { continue }

            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

            let rc: Int32 = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                hits.append(ip)
                _ = Darwin.close(fd)
                continue
            }
            if errno != EINPROGRESS {
                _ = Darwin.close(fd)
                continue
            }
            fds.append(fd)
            ips.append(ip)
        }

        let started = Date()
        var waitMS = timeoutMS
        while !fds.isEmpty && waitMS > 0 {
            var pollFds = fds.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
            let n = pollFds.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return poll(base, nfds_t(buf.count), waitMS)
            }
            if n <= 0 { break }

            var keepFds: [Int32] = []
            var keepIps: [String] = []
            for (idx, pfd) in pollFds.enumerated() {
                if pfd.revents == 0 {
                    keepFds.append(fds[idx])
                    keepIps.append(ips[idx])
                    continue
                }
                var soErr: Int32 = 0
                var elen = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fds[idx], SOL_SOCKET, SO_ERROR, &soErr, &elen)
                if soErr == 0 { hits.append(ips[idx]) }
                _ = Darwin.close(fds[idx])
            }
            fds = keepFds
            ips = keepIps

            let elapsed = Int32(Date().timeIntervalSince(started) * 1000)
            waitMS = timeoutMS - elapsed
        }
        for fd in fds { _ = Darwin.close(fd) }

        return hits.sorted { ipTail($0) < ipTail($1) }
    }

    /// 探测单个 IP 的 8080 端口是否可连
    static func probeOne(_ ip: String, timeoutMS: Int32 = SubnetScanner.timeoutMS) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return false }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return false }
        defer { _ = Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        let rc: Int32 = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        if errno != EINPROGRESS { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let n = poll(&pfd, 1, timeoutMS)
        if n <= 0 { return false }

        var soErr: Int32 = 0
        var elen = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &elen)
        return soErr == 0
    }

    private static func ipTail(_ ip: String) -> Int {
        Int(ip.split(separator: ".").last.map(String.init) ?? "0") ?? 0
    }
}

// MARK: - 口令校验（真实 WebSocket 握手，对齐安卓 verifyPassword）

enum PasswordVerifier {

    private final class Box {
        private let lock = NSLock()
        private var _value = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); _value = newValue; lock.unlock() }
        }
        private var _tries = 0
        func nextTry() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if _tries >= 3 { return false }
            _tries += 1
            return true
        }
    }

    /// 用 hello 握手校验口令：收到 welcome = 正确，auth-failed = 错误
    static func verify(ip: String, pwd: String, timeout: TimeInterval = 1.6) -> Bool {
        guard let url = URL(string: "ws://\(ip):\(SubnetScanner.port)") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 0.5
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: url)
        task.resume()

        let payload: [String: Any] = ["type": "hello", "name": "scanner", "pwd": pwd]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            task.send(.string(text)) { _ in }
        }

        let sem = DispatchSemaphore(value: 0)
        let box = Box()

        func listen() {
            task.receive { result in
                switch result {
                case .success(let message):
                    if case .string(let text) = message,
                       let data = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data),
                       let json = obj as? [String: Any],
                       let type = json["type"] as? String {
                        if type == "welcome" {
                            box.value = true
                            sem.signal()
                            return
                        }
                        if type == "auth-failed" {
                            box.value = false
                            sem.signal()
                            return
                        }
                    }
                    if box.nextTry() {
                        listen()
                    } else {
                        sem.signal()
                    }
                case .failure:
                    sem.signal()
                }
            }
        }
        listen()

        _ = sem.wait(timeout: .now() + timeout)
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        return box.value
    }
}
