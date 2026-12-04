package com.kang.walkie

import android.content.Intent
import android.os.Bundle
import android.text.InputType
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity

/** 创建频道：昵称/频道名/口令均自动预填，可手动修改 */
class CreateChannelActivity : AppCompatActivity() {

    private lateinit var etNick: EditText
    private lateinit var etChannelName: EditText
    private lateinit var etPwd: EditText
    private lateinit var tvLocalIp: TextView
    private var pwdVisible = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_create_channel)

        val prefs = getSharedPreferences("walkie", MODE_PRIVATE)

        etNick = findViewById(R.id.etNick)
        etChannelName = findViewById(R.id.etChannelName)
        etPwd = findViewById(R.id.etPwd)
        tvLocalIp = findViewById(R.id.tvLocalIp)
        val btnRegen = findViewById<Button>(R.id.btnRegen)
        val btnEye = findViewById<Button>(R.id.btnEye)
        val btnCreate = findViewById<Button>(R.id.btnCreate)
        findViewById<View>(R.id.btnBack).setOnClickListener { finish() }

        // 自动预填：昵称（记住的上次值 → 手机型号）、频道名、随机口令
        val savedNick = prefs.getString("nick", "") ?: ""
        val nick = savedNick.ifEmpty { android.os.Build.MODEL }
        etNick.setText(nick)
        val savedChannel = prefs.getString("channel", "") ?: ""
        etChannelName.setText(savedChannel.ifEmpty { "${nick}的频道" })
        etPwd.setText(prefs.getString("pwd", "")?.takeIf { it.length >= 4 } ?: randomPassword())

        tvLocalIp.text = NetUtil.lanIp()?.let { "http://$it:${MainActivity.HTTP_PORT}" } ?: "未连接 WiFi"

        etNick.setOnFocusChangeListener { _, hasFocus ->
            if (!hasFocus && etChannelName.text.toString()
                    .endsWith("的频道") && etChannelName.text.toString().isNotEmpty()) {
                etChannelName.setText("${etNick.text.toString().trim()}的频道")
            }
        }

        btnRegen.setOnClickListener { etPwd.setText(randomPassword()) }
        btnEye.setOnClickListener {
            pwdVisible = !pwdVisible
            etPwd.inputType = if (pwdVisible)
                InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_NORMAL
            else
                InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
            etPwd.setSelection(etPwd.text.length)
        }

        btnCreate.setOnClickListener {
            val newNick = etNick.text.toString().trim().ifEmpty { android.os.Build.MODEL }
            val channel = etChannelName.text.toString().trim().ifEmpty { "${newNick}的频道" }
            val pwd = etPwd.text.toString().trim()
            if (pwd.length < 4) {
                Toast.makeText(this, "口令至少 4 位数字", Toast.LENGTH_SHORT).show()
                return@setOnClickListener
            }
            prefs.edit()
                .putString("nick", newNick)
                .putString("channel", channel)
                .putString("pwd", pwd)
                .apply()

            startActivity(Intent(this, MainActivity::class.java)
                .putExtra("mode", "host")
                .putExtra("auto", true)
                .putExtra("pwd", pwd)
                .putExtra("nick", newNick)
                .putExtra("channel", channel))
            finish()
        }
    }

    private fun randomPassword(): String = (100000..999999).random().toString()
}
