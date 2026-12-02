import SwiftUI
import UIKit
import AVFoundation

@main
struct LanWalkieApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// 当前弹出的选择面板
private enum ActiveSheet: String, Identifiable {
    case create
    case join
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var engine = WalkieEngine()
    @State private var nick = UIDevice.current.name
    @State private var pwd = UserDefaults.standard.string(forKey: "walkie_pwd") ?? ""
    @State private var hostInput = ""
    @State private var activeSheet: ActiveSheet?
    @State private var pressing = false
    @State private var micDenied = false

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 16) {
                Text("局 域 网 对 讲 机")
                    .font(.title2).fontWeight(.semibold)
                    .padding(.top, 28)
                Text("LAN WALKIE-TALKIE · 半双工 · 按住说话")
                    .font(.caption).foregroundColor(.secondary)

                HStack(spacing: 8) {
                    Circle()
                        .fill(engine.connected ? Color.green : Color.gray)
                        .frame(width: 10, height: 10)
                    Text(engine.status).font(.subheadline).foregroundColor(.secondary)
                    Spacer()
                    if engine.connected {
                        Button("断开") { engine.disconnect() }.font(.subheadline)
                    }
                }
                .padding(.horizontal, 24)

                if engine.connected {
                    connectedPanel
                } else {
                    entryPanel
                }

                Spacer(minLength: 8)
            }
            .frame(width: geo.size.width)
        }
        .sheet(item: $activeSheet) { sheet in
            if sheet == .create {
                CreateSheet(pwd: $pwd) { password in
                    UserDefaults.standard.set(password, forKey: "walkie_pwd")
                    engine.setPassword(password)
                    engine.startHost(pwd: password, nick: nick)
                }
            } else {
                JoinSheet(host: $hostInput, pwd: $pwd) { ip, password in
                    UserDefaults.standard.set(password, forKey: "walkie_pwd")
                    engine.setPassword(password)
                    engine.join(host: ip, pwd: password, nick: nick)
                }
            }
        }
        .onAppear(perform: requestMic)
        .alert("需要麦克风权限", isPresented: $micDenied) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("请到 设置 → 隐私与安全性 → 麦克风 中允许「局域网对讲机」使用麦克风，否则无法对讲。")
        }
    }

    private func requestMic() {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async { micDenied = !granted }
        }
    }

    // MARK: 未连接时的入口
    private var entryPanel: some View {
        VStack(spacing: 12) {
            Button(action: { activeSheet = .create }) {
                Label("创建频道（本机当服务端）", systemImage: "radio")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button(action: { activeSheet = .join }) {
                Label("加入频道", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            TextField("设备名称", text: $nick)
                .textFieldStyle(.roundedBorder)

            if !engine.discovered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("发现附近频道：").font(.caption).foregroundColor(.secondary)
                    ForEach(engine.discovered.sorted(by: { $0.key < $1.key }), id: \.key) { item in
                        Button("\(item.value) · \(item.key)") {
                            hostInput = item.key
                            activeSheet = .join
                        }
                        .font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 24)
    }

    // MARK: 已连接后的对讲面板
    private var connectedPanel: some View {
        VStack(spacing: 10) {
            Text(engine.peersText)
                .font(.subheadline).foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)

            Text(engine.talkText.isEmpty ? " " : engine.talkText)
                .font(.headline).foregroundColor(.green)
                .frame(height: 26)

            ZStack {
                Circle()
                    .fill(pressing ? Color.red : Color(red: 0.12, green: 0.54, blue: 0.27))
                    .frame(width: 180, height: 180)
                    .shadow(radius: 8)
                Text("说 话")
                    .font(.title).fontWeight(.bold)
                    .foregroundColor(.white)
            }
            .contentShape(Circle())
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
            .padding(.top, 8)

            Text("按住说话，松手结束")
                .font(.caption2).foregroundColor(.secondary)
        }
    }
}

// MARK: - 创建频道（密码 + 确认，iOS 15 用 Sheet 更稳妥）
private struct CreateSheet: View {
    @Binding var pwd: String
    let onCreate: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Text("设置一个 6 位口令，其他设备输入同样口令即可加入本频道。")
                    .font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TextField("频道口令（如 123456）", text: $pwd)
                    .textFieldStyle(.roundedBorder)
                Button("创建并开台") {
                    onCreate(pwd)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(pwd.isEmpty)
                Spacer()
            }
            .padding()
            .navigationTitle("创建频道")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - 加入频道
private struct JoinSheet: View {
    @Binding var host: String
    @Binding var pwd: String
    let onJoin: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                TextField("服务器 IP（发现的频道已自动填入）", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                TextField("频道口令", text: $pwd)
                    .textFieldStyle(.roundedBorder)
                Button("加入频道") {
                    onJoin(host, pwd)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.isEmpty || pwd.isEmpty)
                Spacer()
            }
            .padding()
            .navigationTitle("加入频道")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
