package com.kang.walkie

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import java.util.concurrent.ConcurrentLinkedQueue
import android.os.Build
import android.os.Bundle
import android.view.MotionEvent
import android.view.View
import android.widget.Button
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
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
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : AppCompatActivity() {

    companion object {
        const val HTTP_PORT = 8080
        const val BEACON_PORT = 56789
        const val SAMPLE_RATE = 16000
        const val FRAME_SAMPLES = 640 // 40ms/帧
        // VOX VAD 参数（每帧 40ms）
        const val VOX_TRIGGER_FRAMES = 3   // 连续 3 帧有声(120ms)才触发，防瞬时噪声误触发
        const val VOX_RELEASE_FRAMES = 15  // 连续 15 帧静音(600ms)释放话权
        const val VOX_RETRY_SILENCE = 25   // 未获授权时静音 1s 复位触发，允许重试
        const val VOX_PRE_MAX = 6          // 预缓冲 6 帧(240ms)，补发首字
    }

    private lateinit var dot: View
    private lateinit var tvStatus: TextView
    private lateinit var tvChannel: TextView
    private lateinit var tvPeers: TextView
    private lateinit var tvTalk: TextView
    private lateinit var btnPtt: Button
    private lateinit var btnQr: View
    private lateinit var btnBack: View
    private lateinit var btnStop: Button
    private lateinit var tvAddr: TextView
    private lateinit var tvPwd: TextView

    // pingInterval：WebSocket 每 5s 发心跳，避免 NanoHTTPD 读超时/中间设备断开空闲连接
    private val okClient = OkHttpClient.Builder()
        .pingInterval(5, java.util.concurrent.TimeUnit.SECONDS)
        .build()
    private var ws: okhttp3.WebSocket? = null
    @Volatile private var closingByUser = false // 主动断开时抑制 onFailure 误报
    private var connected = false
    private var myId = 0
    private var talking = false
    private var currentTalkerId = -1
    private var password = ""
    private var connectedHost = ""
    private var nick = ""
    private var channelName = ""
    private var isHost = false
    private val peers = mutableListOf<JSONObject>()

    private var server: WalkieServer? = null
    private var beaconThread: Thread? = null

    private var audioRecord: AudioRecord? = null
    private var recThread: Thread? = null
    private var audioTrack: AudioTrack? = null

    // ---------- 音质增强（方案B）：抖动缓冲 + 采集端降噪/增益，可开关 ----------
    @Volatile private var audioEnhance = true // 默认开，用户可一键关掉回退到原始链路
    private val audioQueue = ConcurrentLinkedQueue<ByteArray>() // 收到的音频帧先入队
    @Volatile private var playThreadRunning = false
    private var playThread: Thread? = null
    private var playNextTimeNs = 0L // 下一帧的播放时刻（纳秒），匀速播放吸收网络抖动
    private var noiseSuppressor: NoiseSuppressor? = null
    private var agc: AutomaticGainControl? = null

    // ---------- VOX 声控 ----------
    @Volatile private var voxMode = false          // 默认按住说话，用户可切到声控
    @Volatile private var voxSensitivity = 1       // 0=低 1=中 2=高（能量阈值档位）
    @Volatile private var voxWantTalk = false      // VAD 判定"我想说话"（等待/持有话权）
    @Volatile private var voxLocalEnd = false      // 本端静音超时，正在等自己发 talk-end
    private var voxVoiceFrames = 0                 // 连续有声帧计数
    private var voxSilenceFrames = 0               // 连续静音帧计数
    private val voxPreBuf = ConcurrentLinkedQueue<ByteArray>() // 首字预缓冲

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        dot = findViewById(R.id.dot)
        tvStatus = findViewById(R.id.status)
        tvChannel = findViewById(R.id.tvChannel)
        tvPeers = findViewById(R.id.peers)
        tvTalk = findViewById(R.id.talk)
        btnPtt = findViewById(R.id.btnPtt)
        btnQr = findViewById(R.id.btnQr)
        btnBack = findViewById(R.id.btnBack)
        btnStop = findViewById(R.id.btnStop)
        tvAddr = findViewById(R.id.tvAddr)
        tvPwd = findViewById(R.id.tvPwd)

        val prefs = getSharedPreferences("walkie", MODE_PRIVATE)
        audioEnhance = prefs.getBoolean("audio_enhance", true)
        val btnAudioFx = findViewById<View>(R.id.btnAudioFx)
        fun refreshFxLabel() {
            if (btnAudioFx is Button) btnAudioFx.text = if (audioEnhance) "🎚 音质增强：开" else "🎚 音质增强：关"
        }
        refreshFxLabel()
        btnAudioFx.setOnClickListener {
            audioEnhance = !audioEnhance
            prefs.edit().putBoolean("audio_enhance", audioEnhance).apply()
            refreshFxLabel()
            toast(if (audioEnhance) "音质增强已开启（降噪+增益+缓冲）" else "已关闭，恢复原始音质")
        }

        // VOX 模式切换 + 灵敏度档位
        voxMode = prefs.getBoolean("vox_mode", false)
        voxSensitivity = prefs.getInt("vox_sens", 1)
        val btnMode = findViewById<Button>(R.id.btnMode)
        val btnVoxSens = findViewById<Button>(R.id.btnVoxSens)
        fun refreshVoxUi() {
            btnMode.text = if (voxMode) "🎙 声控对讲（点切按住）" else "🎙 按住说话（点切声控）"
            btnPtt.text = if (voxMode) "长按强制说话" else "按住说话"
            btnVoxSens.visibility = if (voxMode) View.VISIBLE else View.GONE
            btnVoxSens.text = "🎚 灵敏度：${arrayOf("低", "中", "高")[voxSensitivity]}"
        }
        btnMode.setOnClickListener {
            stopTalk()
            releaseCapture() // 切换模式先彻底释放采集，避免旧 record 残留
            voxMode = !voxMode
            voxWantTalk = false; voxSilenceFrames = 0; voxVoiceFrames = 0
            voxPreBuf.clear()
            prefs.edit().putBoolean("vox_mode", voxMode).apply()
            refreshVoxUi()
            if (voxMode && connected) startCapture() // 切到声控：常开采集
            toast(if (voxMode) "声控对讲：张嘴即说，静音自动释放" else "按住说话模式")
        }
        btnVoxSens.setOnClickListener {
            voxSensitivity = (voxSensitivity + 1) % 3
            prefs.edit().putInt("vox_sens", voxSensitivity).apply()
            refreshVoxUi()
            toast("声控灵敏度：${arrayOf("低（安静环境）", "中（推荐）", "高（嘈杂/外放）")[voxSensitivity]}")
        }
        refreshVoxUi()

        password = intent.getStringExtra("pwd") ?: prefs.getString("pwd", "") ?: ""
        nick = intent.getStringExtra("nick") ?: prefs.getString("nick", "")?.ifEmpty { Build.MODEL } ?: Build.MODEL
        channelName = intent.getStringExtra("channel") ?: ""
        isHost = intent.getStringExtra("mode") == "host"

        btnQr.visibility = if (isHost) View.VISIBLE else View.GONE
        btnQr.setOnClickListener { showQrDialog() }

        // 频道接入信息：主机显示本机地址，加入端显示服务器地址；点击可复制给其他设备
        val lanIp = NetUtil.lanIp()
        val addrText = if (lanIp != null) "http://$lanIp:$HTTP_PORT" else "未连接 WiFi"
        val serverAddr = intent.getStringExtra("addr") ?: "—"
        tvAddr.text = if (isHost) "地址：$addrText" else "服务器：$serverAddr"
        tvPwd.text = "口令：$password"
        tvAddr.setOnClickListener { copyText(tvAddr.text.toString().substringAfter("："), "地址") }
        tvPwd.setOnClickListener { copyText(password, "口令") }

        btnStop.text = if (isHost) "⏹ 停止服务" else "↩ 退出频道"
        btnBack.setOnClickListener { handleBack() }
        btnStop.setOnClickListener {
            if (isHost) stopAndExit()
            else { disconnect(); exitToModeSelect() }
        }
        btnPtt.isEnabled = false

        // PTT 按钮按下视觉反馈
        btnPtt.setOnTouchListener { v, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    v.setBackgroundResource(R.drawable.bg_ptt_pressed)
                    startTalk(); true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    v.setBackgroundResource(R.drawable.bg_ptt)
                    stopTalk(); true
                }
                else -> false
            }
        }

        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
        }

        // 由创建/加入页带来的自动启动
        if (intent.getBooleanExtra("auto", false)) {
            window.decorView.post {
                if (isHost) {
                    if (channelName.isEmpty()) channelName = "${nick}的频道"
                    startHost()
                } else {
                    val addr = intent.getStringExtra("addr")
                    if (!addr.isNullOrBlank()) connect(addr)
                }
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                toast("麦克风已授权")
            } else {
                toast("未授权麦克风，将无法对讲（可在系统设置中开启）")
            }
        }
    }

    private fun ui(block: () -> Unit) { runOnUiThread(block) }
    private fun toast(msg: String) { ui { Toast.makeText(this, msg, Toast.LENGTH_SHORT).show() } }

    private fun copyText(text: String, label: String) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
        cm.setPrimaryClip(android.content.ClipData.newPlainText(label, text))
        toast("$label 已复制")
    }

    // 返回键：主机模式下若服务仍在运行，先确认停止，避免误操作中断其他设备
    private fun handleBack() {
        if (isHost && server != null) {
            AlertDialog.Builder(this)
                .setTitle("停止服务？")
                .setMessage("频道服务正在运行，停止后其他设备将无法加入或继续对讲。")
                .setPositiveButton("停止并返回") { _, _ -> stopAndExit() }
                .setNegativeButton("取消", null)
                .show()
        } else {
            exitToModeSelect()
        }
    }

    private fun stopAndExit() {
        disconnect()
        stopServer()
        exitToModeSelect()
    }

    private fun exitToModeSelect() {
        startActivity(Intent(this, ModeSelectActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP))
        finish()
    }

    override fun onBackPressed() { handleBack() }

    // ---------- 连接 ----------
    private fun connect(host: String) {
        disconnect()
        connectedHost = host // 记住本次连接的 IP，口令失效时用于清除旧记录
        closingByUser = false // 新连接：恢复错误上报
        ui { tvStatus.text = "连接中…" }
        ws = okClient.newWebSocket(Request.Builder().url("ws://$host:$HTTP_PORT").build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: okhttp3.WebSocket, response: Response) {
                    webSocket.send(JSONObject().put("type", "hello")
                        .put("name", nick.ifEmpty { Build.MODEL }).put("pwd", password).toString())
                }
                override fun onMessage(webSocket: okhttp3.WebSocket, text: String) = handleText(text)
                override fun onMessage(webSocket: okhttp3.WebSocket, bytes: ByteString) = playAudio(bytes.toByteArray())
                override fun onFailure(webSocket: okhttp3.WebSocket, t: Throwable, response: Response?) {
                    if (closingByUser) return // 主动断开（切换模式/退出）时不误报
                    ui { toast("连接失败：${t.message}"); setConnected(false) }
                }
                override fun onClosed(webSocket: okhttp3.WebSocket, code: Int, reason: String) {
                    ui { setConnected(false) }
                }
            })
    }

    private fun disconnect() {
        stopTalk()
        releaseCapture() // 声控常开采集：断开时必须释放麦克风
        stopPlayThread()
        closingByUser = true
        ws?.close(1000, "bye")
        ws = null
        // 给 onFailure/onClosed 一点时间后再复位标志，避免异步回调误报
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ closingByUser = false }, 500)
        setConnected(false)
    }

    private fun handleText(text: String) {
        val msg = try { JSONObject(text) } catch (_: Exception) { return }
        when (msg.optString("type")) {
            "welcome" -> ui {
                myId = msg.optInt("id")
                tvChannel.text = "频道 ${msg.optString("channel")} · 我：${msg.optString("self")}"
                setConnected(true)
                toast("已加入频道 ${msg.optString("channel")}")
            }
            "auth-failed" -> ui {
                disconnect()
                toast(msg.optString("reason"))
                // 口令已变更：清掉旧口令，否则回到列表还是"一键加入"旧口令 → 死循环
                getSharedPreferences("walkie", MODE_PRIVATE)
                    .edit().remove("pwd_$connectedHost").apply()
                // 回加入页并带上该 IP，强制重新输入新口令
                startActivity(Intent(this, JoinChannelActivity::class.java)
                    .putExtra("reauthIp", connectedHost)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP))
                finish()
            }
            "peers" -> ui {
                val arr = msg.optJSONArray("peers") ?: return@ui
                peers.clear()
                for (i in 0 until arr.length()) peers.add(arr.getJSONObject(i))
                renderPeers()
            }
            "talk-granted" -> {
                ui { talking = true; tvTalk.text = if (voxMode) "🎤 声控发言中…" else "（我）讲话中…"; renderPeers() }
                if (voxMode) {
                    // 声控：补发首字——把触发前的预缓冲一次性发给对端
                    var f: ByteArray?
                    while (true) { f = voxPreBuf.poll() ?: break; ws?.send(ByteString.of(*f)) }
                } else {
                    startCapture()
                }
            }
            "talk-start" -> ui {
                currentTalkerId = msg.optInt("id")
                tvTalk.text = "📣 ${msg.optString("name")} 讲话中…"
                renderPeers()
            }
            "talk-end" -> ui { currentTalkerId = -1; tvTalk.text = ""; renderPeers() }
            "talk-busy" -> {
                // 声控申请被拒（别人抢先）：放弃本次，回到待命，稍后可再次触发
                voxWantTalk = false
                ui { toast("信道占用：${msg.optString("talker")} 正在讲话") }
            }
        }
    }

    private fun setConnected(on: Boolean) {
        connected = on
        ui {
            dot.setBackgroundColor(if (on) 0xFF2ECC71.toInt() else 0xFF6B7280.toInt())
            tvStatus.text = if (on) "已连接" else "未连接"
            btnPtt.isEnabled = on
            if (!on) {
                tvPeers.text = "在线设备：-"; tvTalk.text = ""; talking = false
                voxWantTalk = false; voxSilenceFrames = 0; voxVoiceFrames = 0
                voxPreBuf.clear()
            }
        }
        // 声控模式：连接建立后常开采集（VAD 判定何时说话）
        if (on && voxMode) startCapture()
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
        try {
            // timeout=0：NanoHTTPD 会把该值设为每个连接的 SO_TIMEOUT，
            // 若为 5000 则 WebSocket 空闲 5 秒即被服务端断开（已实测确认）
            server = WalkieServer(this, password, channelName.ifEmpty { "${nick}的频道" })
                .also { it.start(0, false) }
            startBeacon()
            connect("127.0.0.1")
        } catch (e: IOException) {
            toast("主机启动失败（端口被占用？）：${e.message}")
            finish()
        }
    }

    private fun stopServer() {
        server?.stop()
        server = null
        beaconThread?.interrupt()
        beaconThread = null
    }

    private fun startBeacon() {
        beaconThread = Thread {
            val data = JSONObject()
                .put("app", "lan-walkie")
                .put("port", HTTP_PORT)
                .put("ch", WalkieServer.sha256(password).take(6).uppercase())
                .put("name", channelName.ifEmpty { "${nick}的频道" })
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

    // ---------- 网页接入二维码 ----------
    private fun showQrDialog() {
        val ip = NetUtil.lanIp()
        if (ip == null) { toast("未连接 WiFi，无法生成接入地址"); return }
        val url = "http://$ip:$HTTP_PORT"
        val bmp = qrBitmap(url) ?: return

        val density = resources.displayMetrics.density
        fun px(dp: Int) = (dp * density).toInt()

        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = android.view.Gravity.CENTER_HORIZONTAL
            setPadding(px(24), px(22), px(24), px(18))
        }
        content.addView(TextView(this).apply {
            text = channelName.ifEmpty { "对讲频道" }
            textSize = 20f
            setTextColor(0xFFFFFFFF.toInt())
            paint.isFakeBoldText = true
            gravity = android.view.Gravity.CENTER
        })
        content.addView(TextView(this).apply {
            text = "其他设备（电脑/手机浏览器）扫此码\n即可打开网页版对讲"
            textSize = 13f
            setTextColor(0xFFAAB2C5.toInt())
            gravity = android.view.Gravity.CENTER
            setPadding(0, px(10), 0, 0)
        })
        content.addView(TextView(this).apply {
            text = "频道口令：$password"
            textSize = 15f
            setTextColor(0xFF33C6F4.toInt())
            paint.isFakeBoldText = true
            gravity = android.view.Gravity.CENTER
            setPadding(0, px(10), 0, 0)
        })
        content.addView(ImageView(this).apply {
            setImageBitmap(bmp)
            setBackgroundColor(0xFFFFFFFF.toInt())
            setPadding(px(10), px(10), px(10), px(10))
            layoutParams = LinearLayout.LayoutParams(px(240), px(240)).apply { topMargin = px(18) }
        })
        content.addView(TextView(this).apply {
            text = "点击空白处关闭"
            textSize = 11f
            setTextColor(0xFF6B7280.toInt())
            gravity = android.view.Gravity.CENTER
            setPadding(0, px(12), 0, 0)
        })

        val dialog = AlertDialog.Builder(this).setView(content).create()
        dialog.window?.setBackgroundDrawableResource(R.drawable.bg_dialog_round)
        dialog.show()
    }

    private fun qrBitmap(text: String): Bitmap? = try {
        val matrix = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 360, 360)
        val bmp = Bitmap.createBitmap(matrix.width, matrix.height, Bitmap.Config.RGB_565)
        for (x in 0 until matrix.width) {
            for (y in 0 until matrix.height) {
                bmp.setPixel(x, y, if (matrix[x, y]) 0xFF0D1321.toInt() else 0xFFFFFFFF.toInt())
            }
        }
        bmp
    } catch (_: Exception) { null }

    // ---------- PTT / 声控 ----------
    // 申请话权：PTT 按下 或 声控检测到声音时调用
    private fun requestTalk() {
        if (!connected || talking || voxWantTalk) return
        voxWantTalk = true
        ws?.send(JSONObject().put("type", "talk-start").toString())
    }

    // PTT 按钮：声控模式下作为"长按强制说话"应急入口
    private fun startTalk() {
        if (!connected || talking) return
        requestTalk() // 采集统一在 talk-granted 后启动（PTT）/ 常开（声控）
    }

    private fun stopTalk() {
        // 声控常开采集不因一次发言结束而释放 record；PTT 模式则释放
        if (talking) {
            talking = false
            ws?.send(JSONObject().put("type", "talk-end").toString())
        }
        voxWantTalk = false
        voxSilenceFrames = 0; voxVoiceFrames = 0
        if (!voxMode) releaseCapture()
        ui { tvTalk.text = "" }
    }

    // 释放采集资源（PTT 或退出时）
    private fun releaseCapture() {
        // 释放本轮采集挂载的效果器，否则下次新建 AudioRecord 可能 session 冲突导致静音
        try { noiseSuppressor?.enabled = false; noiseSuppressor?.release() } catch (_: Exception) {}
        try { agc?.enabled = false; agc?.release() } catch (_: Exception) {}
        noiseSuppressor = null
        agc = null
        recThread = null
        try { audioRecord?.stop() } catch (_: Exception) {}
        try { audioRecord?.release() } catch (_: Exception) {}
        audioRecord = null
    }

    private fun startCapture() {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
            stopTalk()
            return
        }
        if (audioRecord != null) return // 已在采集（声控常开时避免重复创建）
        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val record = AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 2)
        audioRecord = record
        // 采集端挂降噪/自动增益（机型支持时生效；VOICE_COMMUNICATION 自带 AEC，不重复挂）
        if (audioEnhance) {
            val session = record.audioSessionId
            if (NoiseSuppressor.isAvailable()) {
                try { noiseSuppressor = NoiseSuppressor.create(session); noiseSuppressor?.enabled = true }
                catch (_: Exception) {}
            }
            if (AutomaticGainControl.isAvailable()) {
                try { agc = AutomaticGainControl.create(session); agc?.enabled = true }
                catch (_: Exception) {}
            }
        }
        try { record.startRecording() } catch (e: Exception) { toast("麦克风启动失败：${e.message}"); return }
        recThread = Thread {
            val shorts = ShortArray(FRAME_SAMPLES)
            val bytes = ByteArray(FRAME_SAMPLES * 2)
            val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            val threshold = voxThreshold() // 本轮采集的能量阈值（进入线程时锁定，档位改动下轮生效）
            while (recording()) {
                val n = record.read(shorts, 0, FRAME_SAMPLES)
                if (n <= 0) continue
                bb.position(0)
                for (i in 0 until n) bb.putShort(shorts[i])
                val frame = if (n == FRAME_SAMPLES) bytes else bytes.copyOf(n * 2)

                if (!voxMode) {
                    // PTT：拿到话权就原样转发
                    ws?.send(ByteString.of(*frame))
                    continue
                }

                // ---- 声控 VAD：计算本帧能量（RMS）----
                var sum = 0L
                for (i in 0 until n) { val s = shorts[i].toInt(); sum += s * s }
                val rms = kotlin.math.sqrt(sum.toDouble() / n).toInt()
                val loud = rms > threshold

                if (loud) { voxVoiceFrames++; voxSilenceFrames = 0 }
                else { voxSilenceFrames++; voxVoiceFrames = 0 }

                // 预缓冲始终滚动保存最近若干帧（首字补发用）
                voxPreBuf.offer(frame)
                while (voxPreBuf.size > VOX_PRE_MAX) voxPreBuf.poll()

                when {
                    talking -> {
                        // 已获话权：持续外发
                        ws?.send(ByteString.of(*frame))
                        // 静音超时：本端主动释放话权
                        if (voxSilenceFrames >= VOX_RELEASE_FRAMES) {
                            talking = false
                            ws?.send(JSONObject().put("type", "talk-end").toString())
                            voxWantTalk = false
                            voxSilenceFrames = 0
                            ui { tvTalk.text = "" }
                        }
                    }
                    voxWantTalk -> {
                        // 已申请、等待授权期间也转发（减少首字延迟）；杂音帧由服务端仲裁拦截
                        ws?.send(ByteString.of(*frame))
                        if (voxSilenceFrames >= VOX_RETRY_SILENCE) voxWantTalk = false // 长时间没授权则复位重试
                    }
                    currentTalkerId < 0 && voxVoiceFrames >= VOX_TRIGGER_FRAMES -> {
                        // 检测到语音且信道空闲：申请话权
                        requestTalk()
                    }
                }
            }
        }.also { it.isDaemon = true; it.start() }
    }

    // 灵敏度档位对应的 RMS 阈值（PCM16 幅值 0~32767）
    private fun voxThreshold(): Int = when (voxSensitivity) {
        0 -> 900   // 低灵敏：安静环境，需较大声
        2 -> 260   // 高灵敏：嘈杂/外放，轻声也触发
        else -> 500 // 中：推荐
    }

    // 声控常开判定：声控模式持续采集；PTT 模式仅发言期间采集
    private fun recording(): Boolean = audioRecord != null && (voxMode || talking)

    private fun ensureTrack() {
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
    }

    private fun writeTrack(data: ByteArray) {
        try { ensureTrack(); audioTrack?.write(data, 0, data.size) }
        catch (_: Exception) { /* 音频输出不可用 */ }
    }

    // 收到音频帧：增强模式入队交给缓冲线程匀速播放；关闭时保持原始「收到即播」
    private fun playAudio(data: ByteArray) {
        if (!audioEnhance) { writeTrack(data); return }
        audioQueue.offer(data)
        if (!playThreadRunning) startPlayThread()
    }

    private fun startPlayThread() {
        playThreadRunning = true
        playThread = Thread {
            val frameNs = FRAME_SAMPLES * 1_000_000_000L / SAMPLE_RATE // 每帧 40ms
            // 攒够 2 帧再开播，吸收起步抖动；最多等 250ms
            val t0 = System.nanoTime()
            while (playThreadRunning && audioQueue.size < 2 && System.nanoTime() - t0 < 250_000_000L) {
                Thread.sleep(5)
            }
            playNextTimeNs = System.nanoTime()
            while (playThreadRunning) {
                val frame = audioQueue.poll()
                if (frame == null) {
                    // 队列空：短暂等待，连续空 500ms 则退出线程（对方说话结束）
                    var idleWaits = 0
                    while (playThreadRunning && audioQueue.isEmpty() && idleWaits < 50) {
                        Thread.sleep(10); idleWaits++
                    }
                    if (audioQueue.isEmpty()) break
                    playNextTimeNs = System.nanoTime() // 重新开播，重置时钟
                    continue
                }
                writeTrack(frame)
                playNextTimeNs += frameNs
                val delayMs = (playNextTimeNs - System.nanoTime()) / 1_000_000L
                if (delayMs > 0) {
                    try { Thread.sleep(delayMs) } catch (_: InterruptedException) { break }
                } else {
                    // 落后太多（缓冲堆积）则丢弃积压，防止越播越延迟
                    if (delayMs < -frameNs / 1_000_000L) {
                        playNextTimeNs = System.nanoTime()
                        while (audioQueue.poll() != null) { /* drain */ }
                    }
                }
            }
            playThreadRunning = false
        }.also { it.isDaemon = true; it.start() }
    }

    private fun stopPlayThread() {
        playThreadRunning = false
        audioQueue.clear()
        playThread = null
    }

    override fun onDestroy() {
        stopPlayThread()
        disconnect()
        releaseCapture()
        stopServer()
        try { audioTrack?.release() } catch (_: Exception) {}
        audioTrack = null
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

    override fun serveHttp(session: fi.iki.elonen.NanoHTTPD.IHTTPSession?): fi.iki.elonen.NanoHTTPD.Response =
        try {
            newChunkedResponse(fi.iki.elonen.NanoHTTPD.Response.Status.OK, "text/html", appContext.assets.open("index.html"))
        } catch (_: Exception) {
            newFixedLengthResponse(fi.iki.elonen.NanoHTTPD.Response.Status.NOT_FOUND, "text/plain", "index.html missing")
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
