import SwiftUI

@main
struct LanWalkieApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @StateObject private var engine = WalkieEngine()
    @State private var nick = UIDevice.current.name
    @State private var pwd = UserDefaults.standard.string(forKey: "walkie_pwd") ?? ""
    @State private var hostInput = ""
    @State private var showPwdDialog = false
    @State private var showJoinSheet = false
    @State private var dialogMode = 0 // 1=创建

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 16) {
                Text("局 域 网 对 讲 机")
                    .font(.title2).fontWeight(.semibold).tracking(4)
                    .padding(.top, 28)
                Text("LAN WALKIE-TALKIE · 半双工 · 按住说话")
                    .font(.caption).foregroundColor(.secondary)

                HStack {
                    Circle().fill(engine.status == "已连接" ? Color.green : Color.gray)
                        .frame(width: 10, height: 10)
                    Text(engine.status).font(.subheadline).foregroundColor(.secondary)
                    Spacer()
                    if engine.status != "未连接" {
                        Button("重选") { engine.disconnect() }.font(.subheadline)
                    }
                }
                .padding(.horizontal, 24)

                if engine.status == "未连接" {
                    VStack(spacing: 12) {
                        Button(action: { dialogMode = 1; showPwdDialog = true }) {
                            Label("创建频道（本机当服务端）", systemImage: "radio")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button(action: { showJoinSheet = true }) {
                            Label("加入频道", systemImage: "antenna.radiowaves.left.and.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        TextField("设备名称", text: $nick)
                            .textFieldStyle(.roundedBorder)
                            .padding(.horizontal)
                    }
                    .padding(.horizontal, 24)

                    if !engine.discovered.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("发现附近频道：").font(.caption).foregroundColor(.secondary)
                            ForEach(engine.discovered.sorted(by: { $0.key < $1.key }), id: \.key) { ip, name in
                                Button("\(name) · \(ip)") {
                                    hostInput = ip
                                    showJoinSheet = true
                                }
                                .font(.subheadline)
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                } else {
                    Text(engine.peersText)
                        .font(.subheadline).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                    Text(engine.talkText)
                        .font(.headline).foregroundColor(.green)
                        .frame(height: 30)

                    Button(action: {}) {
                        Text("说 话")
                            .font(.title).fontWeight(.bold)
                            .foregroundColor(.white)
                            .frame(width: 180, height: 180)
                            .background(engine.talkText.contains("我") ? Color.red : Color(red: 0.12, green: 0.54, blue: 0.27))
                            .clipShape(Circle())
                            .shadow(radius: 8)
                    }
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0, pressing: { pressing in
                            if pressing { engine.pttDown() } else { engine.pttUp() }
                        }, perform: {})
                    )
                    .padding(.top, 20)
                }

                Spacer()
            }
            .frame(width: geo.size.width)
        }
        .alert("创建频道 · 设置口令", isPresented: $showPwdDialog) {
            TextField("频道口令（6 位）", text: $pwd)
            Button("取消", role: .cancel) {}
            Button("创建") {
                UserDefaults.standard.set(pwd, forKey: "walkie_pwd")
                engine.setPassword(pwd)
                engine.startHost(pwd: pwd, nick: nick)
            }
        } message: {
            Text("把口令告诉其他设备，他们输入口令后即可加入。")
        }
        .sheet(isPresented: $showJoinSheet) {
            JoinSheet(host: $hostInput, pwd: $pwd) { ip, password in
                UserDefaults.standard.set(password, forKey: "walkie_pwd")
                engine.setPassword(password)
                engine.join(host: ip, pwd: password, nick: nick)
            }
        }
    }
}

private struct JoinSheet: View {
    @Binding var host: String
    @Binding var pwd: String
    let join: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                TextField("服务器 IP（发现的频道已自动填入）", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                TextField("频道口令（6 位）", text: $pwd)
                    .textFieldStyle(.roundedBorder)
                Button("加入频道") {
                    join(host, pwd)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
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
    }
}
