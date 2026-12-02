package com.kang.walkie

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.view.MotionEvent
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import fi.iki.elonen.NanoHTTPD
import fi.iki.elonen.NanoWSD
import fi.iki.elonen.NanoWSD.WebSocket
import fi.iki.elonen.NanoWSD.WebSocketFrame
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : AppCompatActivity() {

    companion object {
        const val HTTP_PORT = 8080
        const val BEACON_PORT = 56789
        const val SAMPLE_RATE = 16000
        const val FRAME_SAMPLES = 640 // 40ms/帧
    }

    private lateinit var dot: View
    private lateinit var tvStatus: TextView
    private lateinit var swHost: Switch
    private lateinit var etAddr: EditText
    private lateinit var etNick: EditText
    private lateinit var btnConnect: Button
    private lateinit var btnMode: Button
    private lateinit var tvPeers: TextView
    private lateinit var tvTalk: TextView
    private lateinit var btnPtt: Button

    private val okClient = OkHttpClient()
    private var ws: okhttp3.WebSocket? = null
    private var connected = false
    private var myId = 0
    private var talking = false
    private var currentTalkerId = -1
    private var password = ""
    private var hostName = ""
    private val peers = mutableListOf<JSONObject>()
    private val discovered = ConcurrentHashMap<String, String>() // ip -> 频道显示名

    private var server: WalkieServer? = null
    private var beaconThread: Thread? = null
    private var discoveryThread: Thread? = null

    private var audioRecord: AudioRecord? = null
    private var recThread: Thread? = null
    private var audioTrack: AudioTrack? = null

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        dot = findViewById(R.id.dot)
        tvStatus = findViewById(R.id.status)
        swHost = findViewById(R.id.swHost)
        etAddr = findViewById(R.id.etAddr)
        etNick = findViewById(R.id.etNick)
        btnConnect = findViewById(R.id.btnConnect)
        btnMode = findViewById(R.id.btnMode)
        tvPeers = findViewById(R.id.tvPeers)
        tvTalk = findViewById(R.id.tvTalk)
        btnPtt = findViewById(R.id.btnPtt)

        swHost.isEnabled = false // 模式由启动向导决定，此处仅作状态显示
        etNick.setText(getPreferences(MODE_PRIVATE).getString("nick", Build.MODEL))
        password = getPreferences(MODE_PRIVATE).getString("pwd", "") ?: ""
        btnPtt.isEnabled = false

        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
        }

        btnConnect.setOnClickListener { if (connected) disconnect() else showJoinDialog() }
        btnMode.setOnClickListener { showModeDialog() }

        btnPtt.setOnTouchListener { _, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { startTalk(); true }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { stopTalk(); true }
                else -> false
            }
        }

        showModeDialog()
    }

    private fun ui(block: () -> Unit) { runOnUiThread(block) }
    private fun toast(msg: String) { ui { Toast.makeText(this, msg, Toast.LENGTH_SHORT).show() } }

    // ---------- 启动向导 ----------
    private fun showModeDialog() {
        disconnect()
        stopServer()
        AlertDialog.Builder(this)
            .setTitle("选择模式")
            .setMessage("创建频道：本机作为服务端，把口令告诉其他设备。\n加入频道：自动发现附近频道，输入口令加入。")
            .setPositiveButton("创建频道") { _, _ -> showCreateDialog() }
            .setNegativeButton("加入频道") { _, _ -> showJoinDialog() }
            .setCancelable(false)
            .show()
    }

    private fun showCreateDialog() {
        val input = EditText(this).apply {
            hint = "频道口令（6 位）"
            setText(password.ifEmpty { randomPassword() })
            inputType = android.text.InputType.TYPE_CLASS_NUMBER
            maxLines = 1
        }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 24, 48, 0)
            addView(input)
        }
        AlertDialog.Builder(this)
            .setTitle("创建频道 · 设置口令")
            .setMessage("其他设备需输入此口令才能加入，请记住并告知他们。")
            .setView(box)
            .setPositiveButton("创建") { _, _ ->
                val pwd = input.text.toString().trim()
                if (pwd.length < 4) { toast("口令至少 4 位"); return@setPositiveButton }
                password = pwd
                savePrefs()
                startHost()
            }
            .setNegativeButton("返回") { _, _ -> showModeDialog() }
            .setCancelable(false)
            .show()
    }

    private fun showJoinDialog() {
        startDiscovery()
        val items = discovered.entries.map { "${it.value}（${it.key}）" }
            .ifEmpty { listOf("手动输入服务器地址") }
        AlertDialog.Builder(this)
            .setTitle("选择要加入的频道")
            .setItems(items.toTypedArray()) { _, i ->
                val ip = discovered.keys.elementAtOrNull(i)
                showJoinPasswordDialog(ip)
            }
            .setNeutralButton("刷新列表") { _, _ -> showJoinDialog() }
            .setNegativeButton("返回") { _, _ -> showModeDialog() }
            .show()
    }

    private fun showJoinPasswordDialog(ip: String?) {
        val etIp = EditText(this).apply {
            hint = "服务器 IP"
            setText(ip ?: etAddr.text.toString().ifEmpty { discoveredAddr() ?: "" })
            maxLines = 1
        }
        val etPwd = EditText(this).apply {
            hint = "频道口令"
            setText(password)
            inputType = android.text.InputType.TYPE_CLASS_NUMBER
            maxLines = 1
        }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 16, 48, 0)
            addView(etIp)
            addView(etPwd)
        }
        AlertDialog.Builder(this)
            .setTitle("加入频道")
            .setView(box)
            .setPositiveButton("加入") { _, _ ->
                val host = etIp.text.toString().trim()
                val pwd = etPwd.text.toString().trim()
                if (host.isEmpty() || pwd.isEmpty()) { toast("请填写 IP 和口令"); return@setPositiveButton }
                password = pwd
                savePrefs()
                connect(host)
            }
            .setNegativeButton("返回") { _, _ -> showJoinDialog() }
            .show()
    }

    private fun randomPassword(): String = (100000..999999).random().toString()

    private fun savePrefs() {
        getPreferences(MODE_PRIVATE).edit()
            .putString("pwd", password)
            .putString("nick", etNick.text.toString().trim())
            .apply()
    }

    private fun discoveredAddr(): String? = discovered.keys.firstOrNull()

    // ---------- 连接 ----------
    private fun connect(host: String) {
        disconnect()
        ui { tvStatus.text = "连接中…"; etAddr.setText(host) }
        ws = okClient.newWebSocket(Request.Builder().url("ws://$host:$HTTP_PORT").build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: okhttp3.WebSocket, response: Response) {
                    val nick = etNick.text.toString().trim().ifEmpty { Build.MODEL }
                    webSocket.send(JSONObject().put("type", "hello")
                        .put("name", nick).put("pwd", password).toString())
                }
                override fun onMessage(webSocket: okhttp3.WebSocket, text: String) = handleText(text)
                override fun onMessage(webSocket: okhttp3.WebSocket, bytes: ByteString) = playAudio(bytes.toByteArray())
                override fun onFailure(webSocket: okhttp3.WebSocket, t: Throwable, response: Response?) {
                    ui { toast("连接失败：${t.message}"); setConnected(false) }
                }
                override fun onClosed(webSocket: okhttp3.WebSocket, code: Int, reason: String) {
                    ui { setConnected(false) }
                }
            })
    }

    private fun disconnect() {
        stopTalk()
        ws?.close(1000, "bye")
        ws = null
        setConnected(false)
    }

    private fun handleText(text: String) {
        val msg = try { JSONObject(text) } catch (_: Exception) { return }
        when (msg.optString("type")) {
            "welcome" -> ui {
                myId = msg.optInt("id")
                setConnected(true)
                toast("已加入频道 ${msg.optString("channel")}")
            }
            "auth-failed" -> ui {
                disconnect()
                toast(msg.optString("reason"))
                showJoinDialog()
            }
            "peers" -> ui {
                val arr = msg.optJSONArray("peers") ?: return@ui
                peers.clear()
                for (i in 0 until arr.length()) peers.add(arr.getJSONObject(i))
                renderPeers()
            }
            "talk-granted" -> {
                ui { talking = true; tvTalk.text = "（我）讲话中…"; renderPeers() }
                startCapture()
            }
            "talk-start" -> ui {
                currentTalkerId = msg.optInt("id")
                tvTalk.text = "${msg.optString("name")} 讲话中…"
                renderPeers()
            }
            "talk-end" -> ui { currentTalkerId = -1; tvTalk.text = ""; renderPeers() }
            "talk-busy" -> ui { toast("信道占用：${msg.optString("talker")} 正在讲话") }
        }
    }

    private fun setConnected(on: Boolean) {
        connected = on
        ui {
            dot.setBackgroundColor(if (on) 0xFF2ECC71.toInt() else 0xFF6B7280.toInt())
            tvStatus.text = if (on) "已连接" else "未连接"
            btnConnect.text = if (on) "断开" else "重选频道"
            btnPtt.isEnabled = on
            if (!on) { tvPeers.text = "在线设备：-"; tvTalk.text = ""; talking = false }
        }
    }

    private fun renderPeers() {
        val sb = StringBuilder("在线 ${peers.size} 台：")
        for (p in peers) {
            val id = p.optInt("id")
            val name = p.optString("name")
            when {
                id == myId -> sb.append("我（$name）")
                id == currentTalkerId -> sb.append("📣$name")
                else -> sb.append(name)
            }
            sb.append("  ")
        }
        tvPeers.text = sb.toString().trim()
    }

    // ---------- 主机模式 ----------
    private fun startHost() {
        stopServer()
        hostName = etNick.text.toString().trim().ifEmpty { Build.MODEL }
        try {
            server = WalkieServer(this, password, hostName).also { it.start(5000, false) }
            startBeacon()
            ui { swHost.isChecked = true; etAddr.setText("127.0.0.1") }
            connect("127.0.0.1")
        } catch (e: IOException) {
            toast("主机启动失败（端口被占用？）：${e.message}")
            showModeDialog()
        }
    }

    private fun stopServer() {
        server?.stop()
        server = null
        beaconThread?.interrupt()
        beaconThread = null
        ui { swHost.isChecked = false }
    }

    private fun startBeacon() {
        beaconThread = Thread {
            val data = JSONObject()
                .put("app", "lan-walkie")
                .put("port", HTTP_PORT)
                .put("ch", WalkieServer.sha256(password).take(6).uppercase())
                .put("name", "$hostName-主机")
                .toString().toByteArray()
            try {
                DatagramSocket().use { sock ->
                    sock.broadcast = true
                    while (!Thread.currentThread().isInterrupted) {
                        sock.send(DatagramPacket(data, data.size,
                            InetAddress.getByName("255.255.255.255"), BEACON_PORT))
                        Thread.sleep(3000)
                    }
                }
            } catch (_: Exception) { /* 退出线程 */ }
        }.also { it.isDaemon = true; it.start() }
    }

    private fun startDiscovery() {
        if (discoveryThread?.isAlive == true) return
        discoveryThread = Thread {
            try {
                DatagramSocket(null).use { sock ->
                    sock.reuseAddress = true
                    sock.bind(InetSocketAddress(BEACON_PORT))
                    val buf = ByteArray(1024)
                    while (!Thread.currentThread().isInterrupted && server == null) {
                        val packet = DatagramPacket(buf, buf.size)
                        sock.receive(packet)
                        val json = try {
                            JSONObject(String(packet.data, 0, packet.length))
                        } catch (_: Exception) { continue }
                        if (json.optString("app") != "lan-walkie") continue
                        val ip = packet.address.hostAddress ?: continue
                        discovered[ip] = "${json.optString("name")} [${json.optString("ch")}]"
                    }
                }
            } catch (_: Exception) { /* 退出线程 */ }
        }.also { it.isDaemon = true; it.start() }
    }

    // ---------- PTT ----------
    private fun startTalk() {
        if (!connected || talking) return
        ws?.send(JSONObject().put("type", "talk-start").toString())
    }

    private fun stopTalk() {
        if (!talking) return
        talking = false
        ws?.send(JSONObject().put("type", "talk-end").toString())
        try { audioRecord?.stop() } catch (_: Exception) {}
        try { audioRecord?.release() } catch (_: Exception) {}
        audioRecord = null
        ui { tvTalk.text = "" }
    }

    private fun startCapture() {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
            stopTalk()
            return
        }
        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val record = AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 2)
        audioRecord = record
        try { record.startRecording() } catch (e: Exception) { toast("麦克风启动失败：${e.message}"); return }
        recThread = Thread {
            val shorts = ShortArray(FRAME_SAMPLES)
            val bytes = ByteArray(FRAME_SAMPLES * 2)
            val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            while (recording()) {
                val n = record.read(shorts, 0, FRAME_SAMPLES)
                if (n <= 0) continue
                bb.position(0)
                for (i in 0 until n) bb.putShort(shorts[i])
                val frame = if (n == FRAME_SAMPLES) bytes else bytes.copyOf(n * 2)
                ws?.send(ByteString.of(*frame))
            }
        }.also { it.isDaemon = true; it.start() }
    }

    private fun recording(): Boolean = talking && audioRecord != null

    private fun playAudio(data: ByteArray) {
        try {
            if (audioTrack == null) {
                val minBuf = AudioTrack.getMinBufferSize(SAMPLE_RATE,
                    AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
                audioTrack = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .setAudioFormat(AudioFormat.Builder()
                        .setSampleRate(SAMPLE_RATE)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                    .setBufferSizeInBytes(minBuf * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                audioTrack?.play()
            }
            audioTrack?.write(data, 0, data.size)
        } catch (_: Exception) { /* 音频输出不可用 */ }
    }

    override fun onDestroy() {
        disconnect()
        stopServer()
        try { audioTrack?.release() } catch (_: Exception) {}
        super.onDestroy()
    }
}

// ---------------------------------------------------------------------------
// 内嵌服务端：与 Node 基站同协议（口令校验 + 半双工仲裁 + HTTP 托管对讲网页）
// ---------------------------------------------------------------------------
private class WalkieServer(
    private val appContext: Context,
    private val password: String,
    private val hostName: String
) : NanoWSD(PORT) {

    private val clients = CopyOnWriteArrayList<WalkieSocket>()
    @Volatile private var talker: WalkieSocket? = null
    private val nextId = AtomicInteger(1)
    private val expectedHash = sha256(password)

    companion object {
        private const val PORT = 8080
        fun sha256(s: String): String {
            val bytes = MessageDigest.getInstance("SHA-256").digest(s.toByteArray(Charsets.UTF_8))
            val sb = StringBuilder()
            for (b in bytes) sb.append(String.format("%02X", b.toInt() and 0xff))
            return sb.toString()
        }
    }

    override fun openWebSocket(handshake: fi.iki.elonen.NanoHTTPD.IHTTPSession): WebSocket =
        WalkieSocket(handshake)

    override fun serveHttp(session: fi.iki.elonen.NanoHTTPD.IHTTPSession?): NanoHTTPD.Response =
        try {
            newChunkedResponse(NanoHTTPD.Response.Status.OK, "text/html", appContext.assets.open("index.html"))
        } catch (_: Exception) {
            newFixedLengthResponse(NanoHTTPD.Response.Status.NOT_FOUND, "text/plain", "index.html missing")
        }

    private fun broadcast(obj: JSONObject, exclude: WalkieSocket? = null) {
        val json = obj.toString()
        for (c in clients) if (c !== exclude) try { c.send(json) } catch (_: Exception) {}
    }

    private fun peerList(): String {
        val arr = org.json.JSONArray()
        for (c in clients) arr.put(JSONObject().put("id", c.id).put("name", c.name))
        return JSONObject().put("type", "peers").put("peers", arr).toString()
    }

    inner class WalkieSocket(handshake: fi.iki.elonen.NanoHTTPD.IHTTPSession) : WebSocket(handshake) {
        var id: Int = 0
        var name: String = "设备"
        var authed: Boolean = false

        override fun onOpen() {
            id = nextId.getAndIncrement()
            clients.add(this)
        }

        override fun onMessage(message: WebSocketFrame) {
            if (message.opCode == WebSocketFrame.OpCode.Binary) {
                val bin = message.binaryPayload ?: return
                synchronized(this@WalkieServer) {
                    if (talker === this) {
                        for (c in clients) if (c !== this) try { c.send(bin) } catch (_: Exception) {}
                    }
                }
                return
            }
            if (message.opCode != WebSocketFrame.OpCode.Text) return
            val text = message.textPayload ?: return
            val msg = try { JSONObject(text) } catch (_: Exception) { return }
            when (msg.optString("type")) {
                "hello" -> {
                    if (sha256(msg.optString("pwd")) != expectedHash) {
                        send(JSONObject().put("type", "auth-failed")
                            .put("reason", "频道口令错误").toString())
                        return
                    }
                    authed = true
                    name = msg.optString("name").take(20)
                    send(JSONObject().put("type", "welcome").put("id", id)
                        .put("self", name).put("channel", sha256(password).take(6).uppercase()).toString())
                    for (c in clients) try { c.send(peerList()) } catch (_: Exception) {}
                }
                "talk-start" -> {
                    if (!authed) return
                    synchronized(this@WalkieServer) {
                        if (talker == null) {
                            talker = this
                            send(JSONObject().put("type", "talk-granted").toString())
                            broadcast(JSONObject().put("type", "talk-start")
                                .put("id", id).put("name", name), this)
                        } else {
                            val t = talker
                            send(JSONObject().put("type", "talk-busy")
                                .put("talker", t?.name ?: "?").toString())
                        }
                    }
                }
                "talk-end" -> {
                    if (!authed) return
                    synchronized(this@WalkieServer) {
                        if (talker === this) {
                            talker = null
                            broadcast(JSONObject().put("type", "talk-end").put("id", id))
                        }
                    }
                }
            }
        }

        override fun onPong(message: WebSocketFrame) {}

        override fun onClose(code: WebSocketFrame.CloseCode?, reason: String?, initiatedByRemote: Boolean) {
            clients.remove(this)
            synchronized(this@WalkieServer) {
                if (talker === this) {
                    talker = null
                    broadcast(JSONObject().put("type", "talk-end").put("id", id))
                }
            }
            for (c in clients) try { c.send(peerList()) } catch (_: Exception) {}
        }

        override fun onException(exception: IOException) {}
    }
}
