package com.kang.walkie

import android.content.Intent
import android.os.Bundle
import android.view.View
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity

/** 启动页：选择「创建频道」或「加入频道」 */
class ModeSelectActivity : AppCompatActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_mode_select)

        // 底部显示真实版本号，从系统读取，避免与 APK 文件名不一致
        val version = try {
            packageManager.getPackageInfo(packageName, 0).versionName ?: "1.0"
        } catch (e: Exception) { "1.0" }
        findViewById<TextView>(R.id.tvFooter).text = "局域网内点对点对讲通讯·v$version"

        findViewById<View>(R.id.cardHost).setOnClickListener {
            startActivity(Intent(this, CreateChannelActivity::class.java))
        }
        findViewById<View>(R.id.cardJoin).setOnClickListener {
            startActivity(Intent(this, JoinChannelActivity::class.java))
        }
    }
}
