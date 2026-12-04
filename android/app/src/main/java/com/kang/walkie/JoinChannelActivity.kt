package com.kang.walkie

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress

/** 加入频道：WiFi 列表风格，自动搜索 + 刷新 + 记住口令一键加入 + 手动 IP 兜底 */
class JoinChannelActivity : AppCompatActivity() {

    private lateinit var llList: LinearLayout
    private lateinit var tvEmpty: TextView
    private lateinit var tvHint: TextView
    private lateinit var manualBox: View
    private lateinit var etManualIp: EditText
    private lateinit var etManualPwd: EditText

    private val handler = Handler(Looper.getMainLooper())
    private var discoveryThread: Thread? = null
    @Volatile private var running = false

    // ip -> (频道名, 频道号)
    private val found = LinkedHashMap<String, Pair<String, String>>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_join_channel)

        llList = findViewById(R.id.llChannelList)
        tvEmpty = findViewById(R.id.tvEmpty)
        tvHint = findViewById(R.id.tvHint)
        manualBox = findViewById(R.id.manualBox)
        etManualIp = findViewById(R.id.etManualIp)
        etManualPwd = findViewById(R.id.etManualPwd)
        val btnRefresh = findViewById<Button>(R.id.btnRefresh)
        val btnManualToggle = findViewById<Button>(R.id.btnManualToggle)
        val btnManualJoin = findViewById<Button>(R.id.btnManualJoin)
        findViewById<View>(R.id.btnBack).setOnClickListener { finish() }

        etManualIp.setText(intent.getStringExtra("addr") ?: "")

        // 从对讲页因"口令错误"返回：直接弹出该 IP 的口令输入框，强制重新输入
        val reauthIp = intent.getStringExtra("reauthIp")
        if (!reauthIp.isNullOrBlank()) {
            window.decorView.post { askPassword(reauthIp, forceReauth = true) }
        }

        btnRefresh.setOnClickListener {
            found.clear()
            render()
            tvHint.text = "已刷新，等待下一个广播包（≤3 秒）…"
        }
        btnManualToggle.setOnClickListener {
            manualBox.visibility =
                if (manualBox.visibility == View.GONE) View.VISIBLE else View.GONE
        }
        btnManualJoin.setOnClickListener {
            val ip = etManualIp.text.toString().trim()
            val pwd = etManualPwd.text.toString().trim()
            if (ip.isEmpty() || pwd.isEmpty()) {
                Toast.makeText(this, "请填写 IP 和口令", Toast.LENGTH_SHORT).show()
                return@setOnClickListener
            }
            join(ip, pwd)
        }

        // 10 秒没搜到 → 提示兜底方案
        handler.postDelayed({
            if (!isFinishing && found.isEmpty() && tvEmpty.visibility == View.VISIBLE) {
                tvEmpty.text = "📡\n\n没发现附近频道\n检查双方是否连同一 WiFi\n或使用下方手动输入 IP"
            }
        }, 10000)
    }

    override fun onStart() {
        super.onStart()
        startDiscovery()
    }

    override fun onStop() {
        running = false
        discoveryThread?.interrupt()
        discoveryThread = null
        super.onStop()
    }

    // ---------- 自动发现（监听 UDP 广播） ----------
    private fun startDiscovery() {
        if (discoveryThread?.isAlive == true) return
        running = true
        discoveryThread = Thread {
            try {
                DatagramSocket(null).use { sock ->
                    sock.reuseAddress = true
                    sock.bind(InetSocketAddress(MainActivity.BEACON_PORT))
                    val buf = ByteArray(1024)
                    while (running) {
                        val packet = DatagramPacket(buf, buf.size)
                        sock.receive(packet)
                        val json = try {
                            JSONObject(String(packet.data, 0, packet.length))
                        } catch (_: Exception) { continue }
                        if (json.optString("app") != "lan-walkie") continue
                        val ip = packet.address.hostAddress ?: continue
                        val name = json.optString("name").ifEmpty { "未命名频道" }
                        val ch = json.optString("ch")
                        val isNew = !found.containsKey(ip)
                        found[ip] = Pair(name, ch)
                        if (isNew) handler.post { render() }
                    }
                }
            } catch (_: Exception) { /* 退出 */ }
        }.also { it.isDaemon = true; it.start() }
    }

    // ---------- 列表渲染 ----------
    private fun render() {
        llList.removeAllViews()
        if (found.isEmpty()) {
            tvEmpty.visibility = View.VISIBLE
            tvHint.text = "正在自动搜索附近频道…"
            return
        }
        tvEmpty.visibility = View.GONE
        tvHint.text = "发现 ${found.size} 个频道"
        for ((ip, info) in found) {
            llList.addView(makeRow(ip, info.first, info.second))
        }
    }

    private fun makeRow(ip: String, name: String, ch: String): View {
        val remembered = getSharedPreferences("walkie", MODE_PRIVATE).contains("pwd_$ip")
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 40, 48, 40)
            background = getDrawableCompat()
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = 20 }
        }
        val tvName = TextView(this).apply {
            text = if (remembered) "✓ $name" else name
            setTextColor(0xFFFFFFFF.toInt())
            textSize = 16f
            paint.isFakeBoldText = true
        }
        val tvInfo = TextView(this).apply {
            text = buildString {
                append(ip)
                if (ch.isNotEmpty()) append("  ·  频道 $ch")
                if (remembered) append("\n已记住口令 · 点击加入 / 长按改口令")
                else append("\n点击输入口令加入")
            }
            setTextColor(if (remembered) 0xFF2ECC71.toInt() else 0xFF8A93A8.toInt())
            textSize = 12f
            setPadding(0, 12, 0, 0)
        }
        row.addView(tvName)
        row.addView(tvInfo)
        row.setOnClickListener { onChannelClick(ip) }
        // 长按已记住的频道 → 重新输入口令（口令变更时使用）
        row.setOnLongClickListener {
            askPassword(ip, forceReauth = false)
            true
        }
        return row
    }

    private fun getDrawableCompat(): android.graphics.drawable.Drawable? =
        androidx.core.content.ContextCompat.getDrawable(this, R.drawable.bg_card_ripple)

    private fun onChannelClick(ip: String) {
        val prefs = getSharedPreferences("walkie", MODE_PRIVATE)
        val saved = prefs.getString("pwd_$ip", null)
        if (saved != null) {
            join(ip, saved) // 一键加入
        } else {
            askPassword(ip)
        }
    }

    private fun askPassword(ip: String, forceReauth: Boolean = false) {
        val prefs = getSharedPreferences("walkie", MODE_PRIVATE)
        val saved = prefs.getString("pwd_$ip", null)
        val input = EditText(this).apply {
            hint = "频道口令"
            inputType = android.text.InputType.TYPE_CLASS_NUMBER
            maxLines = 1
            // 主动改口令时预填旧值方便对照；口令失效时清空，避免误点旧口令
            if (!forceReauth && !saved.isNullOrEmpty()) setText(saved)
        }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 24, 48, 0)
            addView(input)
        }
        AlertDialog.Builder(this)
            .setTitle(if (forceReauth) "口令已变更，请重新输入" else "加入 $ip")
            .setMessage(if (forceReauth)
                "该频道的口令已修改，请输入新口令"
            else if (saved != null)
                "修改口令后加入（已预填当前口令）"
            else
                "输入该频道的口令")
            .setView(box)
            .setPositiveButton("加入") { _, _ ->
                val pwd = input.text.toString().trim()
                if (pwd.isEmpty()) { Toast.makeText(this, "请输入口令", Toast.LENGTH_SHORT).show(); return@setPositiveButton }
                join(ip, pwd)
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun join(ip: String, pwd: String) {
        val prefs = getSharedPreferences("walkie", MODE_PRIVATE)
        prefs.edit()
            .putString("pwd_$ip", pwd) // 记住口令 → 下次一键加入
            .putString("pwd", pwd)
            .putString("nick", prefs.getString("nick", "") ?: android.os.Build.MODEL)
            .apply()
        startActivity(Intent(this, MainActivity::class.java)
            .putExtra("mode", "join")
            .putExtra("auto", true)
            .putExtra("addr", ip)
            .putExtra("pwd", pwd)
            .putExtra("nick", prefs.getString("nick", "") ?: android.os.Build.MODEL))
        finish()
    }
}
