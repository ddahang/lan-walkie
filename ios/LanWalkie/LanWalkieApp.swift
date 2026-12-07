import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import Combine

// MARK: - 配色（与安卓端一致）
private extension Color {
    static let walkieBg = Color(red: 0x0D / 255, green: 0x13 / 255, blue: 0x21 / 255)      // #0D1321
    static let walkieCard = Color(red: 0x18 / 255, green: 0x24 / 255, blue: 0x3A / 255)    // #18243A
    static let walkieCyan = Color(red: 0x33 / 255, green: 0xC6 / 255, blue: 0xF4 / 255)    // #33C6F4
    static let walkieCyanHi = Color(red: 0x7F / 255, green: 0xDC / 255, blue: 0xFF / 255)  // #7FDCFF
    static let walkieGreen = Color(red: 0x2E / 255, green: 0xCC / 255, blue: 0x71 / 255)   // #2ECC71
    static let walkieOrange = Color(red: 0xFF / 255, green: 0xB8 / 255, blue: 0x6B / 255)  // #FFB86B
    static let walkieRed = Color(red: 0xFF / 255, green: 0x9B / 255, blue: 0x9B / 255)     // #FF9B9B
    static let walkieText = Color.white
    static let walkieSub = Color(red: 0x8A / 255, green: 0x93 / 255, blue: 0xA8 / 255)     // #8A93A8
    static let walkieSub2 = Color(red: 0xAA / 255, green: 0xB2 / 255, blue: 0xC5 / 255)    // #AAB2C5
    static let walkieDim = Color(red: 0x5A / 255, green: 0x62 / 255, blue: 0x72 / 255)     // #5A6272
}

@main
struct LanWalkieApp: App {
    init() {
        // 预填默认值（对齐安卓 SharedPreferences 语义）
        UserDefaults.standard.register(defaults: [
            "vox_mode": false,
            "vox_sens": 1,
            "audio_enhance": true,
            "nick": "",
            "channel": "",
            "pwd": "",
        ])
    }

    var body: some Scene {
        WindowGroup { RootView() }
    }
}

// MARK: - 页面路由
enum Page: Hashable {
    case create
    case join
    case talk(TalkSetup)
}

struct TalkSetup: Hashable {
    let isHost: Bool
    let pwd: String
    let nick: String
    let channel: String
    let addr: String   // 加入模式的服务器 IP；主机模式为空
}

struct RootView: View {
    @StateObject private var engine = WalkieEngine()
    @State private var path: [Page] = []
    @State private var joinReauthIp: String? = nil   // 口令失效带去加入页强制重输
    @State private var toastText = ""
    @State private var toastWorkItem: DispatchWorkItem?
    @State private var micDenied = false

    var body: some View {
        NavigationStack(path: $path) {
            ModeSelectView()
                .navigationDestination(for: Page.self) { page in
                    switch page {
                    case .create: CreateChannelView(engine: engine) { setup in path.append(.talk(setup)) }
                    case .join: JoinChannelView(engine: engine, reauthIp: $joinReauthIp) { setup in path.append(.talk(setup)) }
                    case .talk(let setup):
                        TalkView(engine: engine, setup: setup, toast: showToast) {
                            // 从对讲页返回模式选择页
                            path.removeAll()
                        }
                    }
                }
        }
        .preferredColorScheme(.dark)
        .background(Color.walkieBg.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if !toastText.isEmpty {
                Text(toastText)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.walkieCard.cornerRadius(14))
                    .padding(.bottom, 30)
                    .transition(.opacity)
            }
        }
        .onAppear {
            engine.showToast = { showToast($0) }
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async { micDenied = !granted }
            }
        }
        .onReceive(engine.$reauthIp) { ip in
            // 口令失效：回到加入页并强制重新输入（对齐安卓 auth-failed 流程）
            guard let ip = ip, !ip.isEmpty else { return }
            joinReauthIp = ip
            path = [.join]
            engine.reauthIp = nil
        }
        .alert("需要麦克风权限", isPresented: $micDenied) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("请到 设置 → 隐私与安全性 → 麦克风 中允许「局域网对讲机」使用麦克风，否则无法对讲。")
        }
    }

    func showToast(_ msg: String) {
        DispatchQueue.main.async {
            self.toastWorkItem?.cancel()
            withAnimation { self.toastText = msg }
            let work = DispatchWorkItem { withAnimation { self.toastText = "" } }
            self.toastWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
        }
    }
}

// MARK: - 通用控件
private struct BackChip: View {
    let label: String
    let color: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(color)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(Color.walkieCard.cornerRadius(14))
        }
    }
}

private struct FieldBox: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14).fill(Color.walkieCard)
    }
}

// MARK: - 页面 1：模式选择（对齐安卓 ModeSelectActivity）
struct ModeSelectView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("局域网对讲机")
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(.walkieText)
                .padding(.top, 36)
            Text("LAN WALKIE-TALKIE")
                .font(.system(size: 12))
                .tracking(4)
                .foregroundColor(.walkieSub)
                .padding(.top, 6)

            Spacer()

            NavigationLink(value: Page.create) {
                ModeCard(icon: "dot.radiowaves.left.and.right",
                         title: "创建频道",
                         desc: "本机创建频道并启动服务\n口令共享 · 多人加入 · 支持网页接入")
            }
            .buttonStyle(CardButtonStyle())
            .frame(height: 210)

            Spacer().frame(height: 20)

            NavigationLink(value: Page.join) {
                ModeCard(icon: "antenna.radiowaves.left.and.right",
                         title: "加入频道",
                         desc: "自动发现附近频道\n输入口令即听即说 · 记住常用频道")
            }
            .buttonStyle(CardButtonStyle())
            .frame(height: 210)

            Spacer()

            VStack(spacing: 4) {
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
                Text("局域网内点对点对讲通讯·v\(version)")
                    .font(.system(size: 11))
                    .foregroundColor(.walkieDim)
                Text("by：吾爱dingqh")
                    .font(.system(size: 11))
                    .foregroundColor(.walkieDim)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.walkieBg.ignoresSafeArea())
        .navigationBarHidden(true)
    }
}

private struct ModeCard: View {
    let icon: String
    let title: String
    let desc: String
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 44))
                .foregroundColor(.walkieCyan)
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.walkieText)
            Text(desc)
                .font(.system(size: 13))
                .foregroundColor(.walkieSub)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
        .background(Color.walkieCard.cornerRadius(28))
    }
}

private struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

// MARK: - 页面 2：创建频道（对齐安卓 CreateChannelActivity）
struct CreateChannelView: View {
    @ObservedObject var engine: WalkieEngine
    let onCreated: (TalkSetup) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var nick = UserDefaults.standard.string(forKey: "nick") ?? ""
    @State private var channel = UserDefaults.standard.string(forKey: "channel") ?? ""
    @State private var pwd = ""
    @State private var pwdVisible = false
    @State private var localIp = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    BackChip(label: "← 返回", color: .walkieCyan) { dismiss() }
                    Text("创建频道")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.walkieText)
                }
                .padding(.top, 16)

                Text("本机将作为服务端，其他设备输入口令加入")
                    .font(.system(size: 13))
                    .foregroundColor(.walkieSub)
                    .padding(.top, 6)

                fieldLabel("设备昵称").padding(.top, 24)
                styledField(placeholder: "设备昵称", text: $nick) { nickChanged() }

                fieldLabel("频道名称（别人在列表里看到的名字）").padding(.top, 16)
                styledField(placeholder: "频道名称", text: $channel)

                fieldLabel("频道口令（其他设备凭此加入）").padding(.top, 16)
                HStack(spacing: 8) {
                    Group {
                        if pwdVisible {
                            TextField("口令", text: $pwd)
                                .keyboardType(.numberPad)
                        } else {
                            SecureField("口令", text: $pwd)
                                .keyboardType(.numberPad)
                        }
                    }
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.walkieText)
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .background(FieldBox())
                    // 对齐 Android：纯数字、最多 8 位
                    .onChange(of: pwd) { v in
                        let digits = String(v.filter { $0.isNumber }.prefix(8))
                        if digits != v { pwd = digits }
                    }

                    chipBtn("🔄") { pwd = randomPassword() }
                        .frame(width: 52, height: 52)
                    chipBtn(pwdVisible ? "👁" : "👁") { pwdVisible.toggle() }
                        .frame(width: 52, height: 52)
                }

                fieldLabel("本机地址（电脑浏览器接入用）").padding(.top, 16)
                Text(localIp)
                    .font(.system(size: 15))
                    .foregroundColor(.walkieCyan)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .background(FieldBox())

                Spacer().frame(height: 32)

                Button {
                    createTapped()
                } label: {
                    Text("🎤 创建频道")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Color(red: 0x0D / 255, green: 0x13 / 255, blue: 0x21 / 255))
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .background(Color.walkieCyan.cornerRadius(16))
                }
                .padding(.bottom, 24)
            }
            .padding(.horizontal, 24)
        }
        .background(Color.walkieBg.ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear {
            // 自动预填：昵称（记住的上次值 → 设备名）、频道名、随机口令（对齐安卓）
            let savedNick = nick.isEmpty ? UIDevice.current.name : nick
            if channel.isEmpty { channel = "\(savedNick)的频道" }
            let savedPwd = UserDefaults.standard.string(forKey: "pwd") ?? ""
            // 旧版本可能存过 4~5 位口令，不再符合 6~8 位规则，直接换成新随机口令
            let savedOk = savedPwd.count >= 6 && savedPwd.count <= 8 && savedPwd.allSatisfy { $0.isNumber }
            pwd = savedOk ? savedPwd : randomPassword()
            refreshLocalIp()
        }
        // 从设置里连好 WiFi / 关掉代理后切回来，地址要跟着变（旧实现只在 onAppear 取一次）
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshLocalIp()
        }
    }

    /// 刷新本机地址显示（只取 WiFi 网卡，见 WalkieEngine.lanIp）
    private func refreshLocalIp() {
        localIp = WalkieEngine.lanIp().map { "http://\($0):\(WalkieEngine.httpPort)" }
            ?? "未连接 WiFi（请先连接 WiFi）"
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundColor(.walkieSub2)
    }

    private func styledField(placeholder: String, text: Binding<String>, onEnd: (() -> Void)? = nil) -> some View {
        TextField(placeholder, text: text)
            .font(.system(size: 15))
            .foregroundColor(.walkieText)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(FieldBox())
            .onSubmit { onEnd?() }
    }

    private func chipBtn(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.walkieCard.cornerRadius(14))
        }
    }

    // 昵称失焦联动频道名（对齐安卓焦点监听）
    private func nickChanged() {
        if channel.hasSuffix("的频道") && !channel.isEmpty {
            let n = nick.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { channel = "\(n)的频道" }
        }
    }

    private func randomPassword() -> String { String(Int.random(in: 100000...999999)) }

    private func createTapped() {
        let newNick = nick.trimmingCharacters(in: .whitespaces).isEmpty ? UIDevice.current.name : nick.trimmingCharacters(in: .whitespaces)
        let ch = channel.trimmingCharacters(in: .whitespaces).isEmpty ? "\(newNick)的频道" : channel.trimmingCharacters(in: .whitespaces)
        let p = pwd.trimmingCharacters(in: .whitespaces)
        // 对齐 Android v1.10.2+：口令限制 6~8 位纯数字
        guard p.count >= 6, p.count <= 8, p.allSatisfy({ $0.isNumber }) else {
            // 用 engine 的 toast 提示（RootView 已注入 showToast）
            engine.showToast?("口令需为 6~8 位纯数字")
            return
        }
        let d = UserDefaults.standard
        d.set(newNick, forKey: "nick")
        d.set(ch, forKey: "channel")
        d.set(p, forKey: "pwd")
        onCreated(TalkSetup(isHost: true, pwd: p, nick: newNick, channel: ch, addr: ""))
    }
}

// MARK: - 页面 3：加入频道（对齐安卓 JoinChannelActivity：自动发现 + 记住口令一键加入 + 手动 IP + 跨网段搜索）

/// 跨网段搜索扫到的候选基站
struct ScanHit: Identifiable, Equatable {
    let ip: String
    let pwdWrong: Bool
    var id: String { ip }
}

struct JoinChannelView: View {
    @ObservedObject var engine: WalkieEngine
    @Binding var reauthIp: String?
    let onJoined: (TalkSetup) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var manualExpanded = false
    @State private var manualIp = ""
    @State private var manualPwd = ""
    @State private var askIp: String? = nil       // 弹口令输入框的目标 IP
    @State private var askPwd = ""                // 弹框预填
    @State private var askForce = false           // 口令失效强制重输
    @State private var showEmptyHint = false

    // 跨网段搜索（对齐安卓 v1.10.1）
    @State private var scanExpanded = false
    @State private var scanSubnet = ""
    @State private var scanPwd = ""
    @State private var scanning = false
    @State private var scanStatus = ""
    @State private var scanHits: [ScanHit] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                BackChip(label: "← 返回", color: .walkieCyan) { dismiss() }
                Text("加入频道")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(.walkieText)
            }
            .padding(.top, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)

            HStack(spacing: 12) {
                Text(hintText)
                    .font(.system(size: 13))
                    .foregroundColor(.walkieSub)
                Spacer()
                BackChip(label: "🔄 刷新", color: .walkieCyan) {
                    engine.resetDiscovery()
                    hintForceRefresh = true
                    showEmptyHint = false
                }
            }
            .padding(.top, 6)
            .padding(.horizontal, 24)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(engine.discovered) { ch in
                        channelRow(ch)
                            .padding(.bottom, 10)
                    }
                    if engine.discovered.isEmpty {
                        Text(emptyText)
                            .font(.system(size: 14))
                            .foregroundColor(.walkieSub)
                            .multilineTextAlignment(.center)
                            .lineSpacing(6)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }

                    Button {
                        manualExpanded.toggle()
                    } label: {
                        Text("连不上？手动输入服务器地址")
                            .font(.system(size: 13))
                            .foregroundColor(.walkieSub)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.walkieCard.cornerRadius(14))
                    }
                    .padding(.top, 12)

                    if manualExpanded {
                        VStack(spacing: 8) {
                            TextField("服务器 IP（如 192.168.1.100）", text: $manualIp)
                                .font(.system(size: 14))
                                .foregroundColor(.walkieText)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.horizontal, 16)
                                .frame(height: 48)
                                .background(FieldBox())
                            TextField("频道口令", text: $manualPwd)
                                .font(.system(size: 14))
                                .foregroundColor(.walkieText)
                                .keyboardType(.numberPad)
                                .padding(.horizontal, 16)
                                .frame(height: 48)
                                .background(FieldBox())
                            Button {
                                let ip = manualIp.trimmingCharacters(in: .whitespaces)
                                let p = manualPwd.trimmingCharacters(in: .whitespaces)
                                guard !ip.isEmpty, !p.isEmpty else {
                                    engine.showToast?("请填写 IP 和口令")
                                    return
                                }
                                join(ip: ip, pwd: p)
                            } label: {
                                Text("加入")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(Color(red: 0x0D / 255, green: 0x13 / 255, blue: 0x21 / 255))
                                    .frame(maxWidth: .infinity, minHeight: 50)
                                    .background(Color.walkieCyan.cornerRadius(16))
                            }
                        }
                        .padding(.top, 8)
                    }

                    // ---------- 跨网段搜索（对齐安卓 v1.10.1） ----------
                    Button {
                        scanExpanded.toggle()
                    } label: {
                        Text("🔍 跨网段搜索（不同部门网段搜不到时用）")
                            .font(.system(size: 13))
                            .foregroundColor(.walkieCyan)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.walkieCard.cornerRadius(14))
                    }
                    .padding(.top, 8)

                    if scanExpanded {
                        VStack(spacing: 8) {
                            TextField("网段前缀（可选，如 192.168.8 或 10.10.0）", text: $scanSubnet)
                                .font(.system(size: 14))
                                .foregroundColor(.walkieText)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.horizontal, 16)
                                .frame(height: 48)
                                .background(FieldBox())

                            TextField("频道口令（可选，填入后扫到即自动匹配加入）", text: $scanPwd)
                                .font(.system(size: 14))
                                .foregroundColor(.walkieText)
                                .keyboardType(.numberPad)
                                .padding(.horizontal, 16)
                                .frame(height: 48)
                                .background(FieldBox())

                            Button {
                                startScan()
                            } label: {
                                Text(scanning ? "搜索中…（约十几秒）" : "开始跨网段搜索")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(Color(red: 0x0D / 255, green: 0x13 / 255, blue: 0x21 / 255))
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background((scanning ? Color.walkieSub : Color.walkieCyan).cornerRadius(16))
                            }
                            .disabled(scanning)

                            if !scanStatus.isEmpty {
                                Text(scanStatus)
                                    .font(.system(size: 12))
                                    .foregroundColor(.walkieSub)
                                    .multilineTextAlignment(.leading)
                                    .lineSpacing(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            ForEach(scanHits) { hit in
                                Button {
                                    askIp = hit.ip
                                    askPwd = scanPwd.trimmingCharacters(in: .whitespaces)
                                    askForce = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(hit.pwdWrong ? "⚠️ \(hit.ip)" : hit.ip)
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundColor(hit.pwdWrong ? .walkieOrange : .walkieCyan)
                                        Text(hit.pwdWrong ? "口令不匹配 · 点击重输口令" : "端口可连 · 点击输入口令加入")
                                            .font(.system(size: 11))
                                            .foregroundColor(.walkieSub)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                    .background(Color.walkieCard.cornerRadius(12))
                                }
                            }
                        }
                        .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.walkieBg.ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear {
            engine.startDiscovering()
            if let ip = reauthIp {
                // 口令失效：直接弹该 IP 的口令输入框（对齐安卓 reauthIp）
                askIp = ip
                askPwd = ""
                askForce = true
                reauthIp = nil
            }
            // 10 秒没搜到 → 兜底提示
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                showEmptyHint = engine.discovered.isEmpty
            }
        }
        .onDisappear { engine.stopDiscovering() }
        .alert(askTitle, isPresented: Binding(get: { askIp != nil }, set: { if !$0 { askIp = nil } })) {
            TextField("频道口令", text: $askPwd)
                .keyboardType(.numberPad)
            Button("加入") {
                let ip = askIp ?? ""
                let p = askPwd.trimmingCharacters(in: .whitespaces)
                askIp = nil
                guard !p.isEmpty else {
                    engine.showToast?("请输入口令")
                    return
                }
                join(ip: ip, pwd: p)
            }
            Button("取消", role: .cancel) { askIp = nil }
        } message: {
            Text(askMessage)
        }
    }

    @State private var hintForceRefresh = false

    private var hintText: String {
        if hintForceRefresh { return "已刷新，等待下一个广播包（≤3 秒）…" }
        return engine.discovered.isEmpty ? "正在自动搜索附近频道…" : "发现 \(engine.discovered.count) 个频道"
    }

    private var emptyText: String {
        showEmptyHint
            ? "📡\n\n没发现附近频道\n检查双方是否连同一 WiFi\n或使用下方手动输入 IP"
            : "📡\n\n正在搜索附近频道…"
    }

    private var askTitle: String {
        guard let ip = askIp else { return "" }
        return askForce ? "口令已变更，请重新输入" : "加入 \(ip)"
    }

    private var askMessage: String {
        if askForce { return "该频道的口令已修改，请输入新口令" }
        let saved = (askIp.flatMap { UserDefaults.standard.string(forKey: "pwd_\($0)") }) != nil
        return saved ? "修改口令后加入（已预填当前口令）" : "输入该频道的口令"
    }

    private func channelRow(_ ch: WalkieEngine.DiscoveredChannel) -> some View {
        let remembered = UserDefaults.standard.string(forKey: "pwd_\(ch.ip)") != nil
        return Button {
            if let saved = UserDefaults.standard.string(forKey: "pwd_\(ch.ip)") {
                join(ip: ch.ip, pwd: saved) // 一键加入
            } else {
                askIp = ch.ip
                askPwd = ""
                askForce = false
            }
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                Text(remembered ? "✓ \(ch.name)" : ch.name)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.walkieText)
                Text(remembered
                     ? "\(ch.ip)  ·  频道 \(ch.ch)\n已记住口令 · 点击加入 / 长按改口令"
                     : "\(ch.ip)\(ch.ch.isEmpty ? "" : "  ·  频道 \(ch.ch)")\n点击输入口令加入")
                    .font(.system(size: 12))
                    .foregroundColor(remembered ? .walkieGreen : Color(red: 0x8A / 255, green: 0x93 / 255, blue: 0xA8 / 255))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(Color.walkieCard.cornerRadius(14))
        }
        .contextMenu {
            Button("修改口令…") {
                askIp = ch.ip
                askPwd = UserDefaults.standard.string(forKey: "pwd_\(ch.ip)") ?? ""
                askForce = false
            }
        }
    }

    // MARK: - 跨网段搜索（对齐安卓 v1.10.1：先探已记住 IP → 手填/推导网段 → 默认三批兜底）

    /// 已记住口令的基站 IP（iOS 端用 pwd_<ip> 记录，等价于安卓 known_hosts）
    private func knownHosts() -> [String] {
        UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("pwd_") }
            .map { String($0.dropFirst(4)) }
            .filter { $0.split(separator: ".").count == 4 }
            .sorted()
    }

    private func startScan() {
        if scanning {
            engine.showToast?("正在搜索中…")
            return
        }

        let manual = scanSubnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = scanPwd.trimmingCharacters(in: .whitespaces)

        let manualSubnets: [String] = manual.isEmpty ? [] : manual
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
            .filter { !$0.isEmpty }

        let known = knownHosts()
        var seenSubnet = Set<String>()
        let derived: [String] = known.compactMap { ip in
            let parts = ip.split(separator: ".")
            guard parts.count >= 3 else { return nil }
            let s = parts.prefix(3).joined(separator: ".")
            return seenSubnet.insert(s).inserted ? s : nil
        }

        // 手动网段优先；否则扫「已记住基站所在网段」；都没有则直接走默认三批
        let firstPlan = manualSubnets.isEmpty ? derived : manualSubnets

        scanning = true
        scanHits = []
        scanStatus = pwd.isEmpty
            ? "🔍 正在跨网段搜索基站…（约几秒）"
            : "🔍 正在搜索并校验口令…（约十几秒）"

        let stop = SubnetScanner.Stop()

        DispatchQueue.global(qos: .userInitiated).async {
            var joinedIp: String?
            var hits: [ScanHit] = []

            func appendHit(_ ip: String, pwdWrong: Bool) {
                if hits.contains(where: { $0.ip == ip }) { return }
                hits.append(ScanHit(ip: ip, pwdWrong: pwdWrong))
                let snapshot = hits
                DispatchQueue.main.async { self.scanHits = snapshot }
            }

            let handler: (String) -> Bool = { ip in
                if pwd.isEmpty {
                    // 未填口令：纯发现，找到即停，出列表让用户点
                    appendHit(ip, pwdWrong: false)
                    return true
                }
                // 填了口令：真实校验，成功→自动加入并停；失败→标记进列表继续扫
                if PasswordVerifier.verify(ip: ip, pwd: pwd) {
                    joinedIp = ip
                    return true
                }
                appendHit(ip, pwdWrong: true)
                DispatchQueue.main.async { self.scanStatus = "口令不匹配，继续搜索…" }
                return false
            }

            if firstPlan.isEmpty {
                SubnetScanner.scan(subnets: [], preferred: known, stop: stop, onFound: handler)
            } else {
                SubnetScanner.scan(subnets: firstPlan, preferred: known, stop: stop, onFound: handler)
                // 优先网段没命中 → 兜底默认三批
                if joinedIp == nil && !stop.isStopped {
                    SubnetScanner.scan(subnets: [], preferred: [], stop: stop, onFound: handler)
                }
            }

            let finalHits = hits
            DispatchQueue.main.async {
                self.scanning = false
                if let ip = joinedIp {
                    self.scanStatus = "✅ 已自动加入基站 \(ip)"
                    self.join(ip: ip, pwd: pwd)
                    return
                }
                self.scanHits = finalHits
                if finalHits.isEmpty {
                    self.scanStatus = "未找到可连接的基站，检查网段是否正确，或改用下方手动输入 IP"
                } else {
                    self.scanStatus = pwd.isEmpty
                        ? "找到 \(finalHits.count) 个可连接基站，点击输入口令加入"
                        : "口令不匹配，点击可重输口令"
                }
            }
        }
    }

    private func join(ip: String, pwd: String) {
        let d = UserDefaults.standard
        d.set(pwd, forKey: "pwd_\(ip)")
        d.set(pwd, forKey: "pwd")
        if d.string(forKey: "nick")?.isEmpty != false {
            d.set(UIDevice.current.name, forKey: "nick")
        }
        let nick = d.string(forKey: "nick") ?? UIDevice.current.name
        onJoined(TalkSetup(isHost: false, pwd: pwd, nick: nick, channel: "", addr: ip))
    }
}

// MARK: - 页面 4：对讲主界面（对齐安卓 MainActivity）
struct TalkView: View {
    @ObservedObject var engine: WalkieEngine
    let setup: TalkSetup
    let toast: (String) -> Void
    let onExit: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var pressing = false
    @State private var showStopConfirm = false
    @State private var showQr = false

    var body: some View {
        VStack(spacing: 0) {
            // 顶栏：返回 / 状态 / 停止服务(主机)或退出频道
            HStack(spacing: 0) {
                BackChip(label: "← 返回", color: .walkieCyan) { handleBack() }
                Circle()
                    .fill(engine.connected ? Color.walkieGreen : Color(red: 0x6B / 255, green: 0x72 / 255, blue: 0x8F / 255))
                    .frame(width: 12, height: 12)
                    .padding(.leading, 16)
                Text(engine.status)
                    .font(.system(size: 15))
                    .foregroundColor(.walkieSub2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                BackChip(label: engine.isHost ? "⏹ 停止服务" : "↩ 退出频道", color: .walkieRed) {
                    if engine.isHost { stopAndExit() } else { exitChannel() }
                }
            }

            Text(engine.channelLine)
                .font(.system(size: 14))
                .foregroundColor(.walkieCyan)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)

            Text(engine.peersText)
                .font(.system(size: 13))
                .foregroundColor(.walkieSub)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)

            // 频道接入信息卡片
            VStack(alignment: .leading, spacing: 0) {
                Text("📡 其他设备可手动输入以下信息加入")
                    .font(.system(size: 12))
                    .foregroundColor(.walkieSub)
                Button {
                    copyText(engine.isHost
                             ? (WalkieEngine.lanIp().map { "http://\($0):\(WalkieEngine.httpPort)" } ?? "未连接 WiFi")
                             : setup.addr)
                } label: {
                    Text(engine.isHost
                         ? "地址：\(WalkieEngine.lanIp().map { "http://\($0):\(WalkieEngine.httpPort)" } ?? "未连接 WiFi")"
                         : "服务器：\(setup.addr)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.walkieCyan)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                }
                Button {
                    copyText(setup.pwd)
                } label: {
                    Text("口令：\(setup.pwd)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.walkieText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
            .padding(16)
            .background(Color.walkieCard.cornerRadius(14))
            .padding(.top, 16)

            Text(engine.talkText.isEmpty ? " " : engine.talkText)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.walkieGreen)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)

            // 音质增强开关（对齐安卓 btnAudioFx）
            Button {
                engine.setAudioEnhance(!engine.audioEnhance)
                toast(engine.audioEnhance ? "音质增强已开启（降噪+增益+缓冲）" : "已关闭，恢复原始音质")
            } label: {
                Text(engine.audioEnhance ? "🎚 音质增强：开" : "🎚 音质增强：关")
                    .font(.system(size: 12))
                    .foregroundColor(.walkieCyan)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(Color.walkieCard.cornerRadius(14))
            }
            .padding(.top, 8)

            // 对讲模式 + 声控灵敏度（对齐安卓 btnMode/btnVoxSens）
            HStack(spacing: 10) {
                Button {
                    let to = !engine.voxMode
                    engine.setVoxMode(to)
                    toast(to ? "声控对讲：张嘴即说，静音自动释放" : "按住说话模式")
                } label: {
                    Text(engine.voxMode ? "🎙 声控对讲（点切按住）" : "🎙 按住说话（点切声控）")
                        .font(.system(size: 12))
                        .foregroundColor(.walkieGreen)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(Color.walkieCard.cornerRadius(14))
                }
                if engine.voxMode {
                    Button {
                        let next = (engine.voxSensitivity + 1) % 3
                        engine.setVoxSensitivity(next)
                        let sensNames = ["低（安静环境）", "中（推荐）", "高（嘈杂/外放）"]
                        let sensShort = ["低", "中", "高"]
                        toast("声控灵敏度：\(sensNames[next])")
                        _ = sensShort
                    } label: {
                        let sensShort = ["低", "中", "高"]
                        Text("🎚 灵敏度：\(sensShort[engine.voxSensitivity])")
                            .font(.system(size: 12))
                            .foregroundColor(.walkieOrange)
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .background(Color.walkieCard.cornerRadius(14))
                    }
                }
            }
            .padding(.top, 8)

            Spacer()

            // PTT 大圆钮（230pt，对齐安卓 230dp）
            ZStack {
                Circle()
                    .fill(pressing ? Color.walkieCyan : Color.walkieCard)
                    .frame(width: 230, height: 230)
                    .overlay(Circle().strokeBorder(pressing ? Color.walkieCyanHi : Color.walkieCyan, lineWidth: 3))
                    .shadow(color: .black.opacity(0.35), radius: 8)
                Text(engine.voxMode ? "长按强制说话" : "按住说话")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(.white)
            }
            .contentShape(Circle())
            .opacity(engine.connected ? 1 : 0.45)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressing {
                            pressing = true
                            engine.pttDown()
                        }
                    }
                    .onEnded { _ in
                        pressing = false
                        engine.pttUp()
                    }
            )

            Spacer()

            // 网页扫码接入（仅主机显示，对齐安卓 btnQr）
            if engine.isHost {
                Button {
                    showQr = true
                } label: {
                    Text("📱 网页扫码接入（分享给电脑/手机浏览器）")
                        .font(.system(size: 13))
                        .foregroundColor(.walkieCyan)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Color.walkieCard.cornerRadius(14))
                }
                .padding(.bottom, 12)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.walkieBg.ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear {
            engine.showToast = toast
            // 由创建/加入页带来的自动启动（对齐安卓 auto extra）
            if setup.isHost {
                engine.startHost(pwd: setup.pwd, nick: setup.nick, channelName: setup.channel)
            } else {
                engine.join(host: setup.addr, pwd: setup.pwd, nick: setup.nick)
            }
        }
        .onDisappear {
            // 页面销毁兜底停止（正常退出路径已在按钮里 stopSession，重复调用幂等）
            engine.stopSession()
        }
        .alert("停止服务？", isPresented: $showStopConfirm) {
            Button("停止并返回", role: .destructive) { stopAndExit() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("频道服务正在运行，停止后其他设备将无法加入或继续对讲。")
        }
        .sheet(isPresented: $showQr) { QrSheet(setup: setup) }
    }

    private func handleBack() {
        if engine.isHost && engine.connected {
            showStopConfirm = true
        } else {
            engine.stopSession()
            onExit()
        }
    }

    private func stopAndExit() {
        engine.stopSession()
        onExit()
    }

    private func exitChannel() {
        engine.stopSession()
        onExit()
    }

    private func copyText(_ text: String) {
        UIPasteboard.general.string = text
        toast("已复制")
    }
}

// MARK: - 网页接入二维码（对齐安卓 showQrDialog）
struct QrSheet: View {
    let setup: TalkSetup
    @Environment(\.dismiss) private var dismiss

    private var url: String {
        WalkieEngine.lanIp().map { "http://\($0):\(WalkieEngine.httpPort)" } ?? ""
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(setup.channel.isEmpty ? "对讲频道" : setup.channel)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.walkieText)
            Text("其他设备（电脑/手机浏览器）扫此码\n即可打开网页版对讲")
                .font(.system(size: 13))
                .foregroundColor(.walkieSub)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
            Text("频道口令：\(setup.pwd)")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.walkieCyan)
            if let img = Self.qrImage(url) {
                Image(uiImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 240, height: 240)
                    .background(Color.white.cornerRadius(10))
                    .padding(.top, 18)
            } else {
                Text("二维码生成失败（\(url.isEmpty ? "未连接 WiFi" : url)）")
                    .font(.footnote).foregroundColor(.walkieRed)
            }
            Text("点击空白处关闭")
                .font(.system(size: 11))
                .foregroundColor(.walkieDim)
                .padding(.top, 12)
        }
        .padding(24)
        .background(Color.walkieCard.cornerRadius(24).overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Color(red: 0x2A / 255, green: 0x3A / 255, blue: 0x55 / 255), lineWidth: 1)))
        .onTapGesture { dismiss() }
    }

    static func qrImage(_ text: String) -> UIImage? {
        guard !text.isEmpty,
              let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        guard let output = filter.outputImage else { return nil }
        let scale: CGFloat = 10
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cg = context.createCGImage(transformed, from: transformed.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
