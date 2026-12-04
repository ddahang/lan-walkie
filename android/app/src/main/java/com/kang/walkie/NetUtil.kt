package com.kang.walkie

import java.net.NetworkInterface
import java.util.Enumeration

object NetUtil {
    /** 取本机局域网 IPv4 地址（排除回环），多网卡时返回第一个 */
    fun lanIp(): String? {
        val nets: Enumeration<NetworkInterface> = NetworkInterface.getNetworkInterfaces() ?: return null
        while (nets.hasMoreElements()) {
            val n = nets.nextElement()
            val addrs: Enumeration<java.net.InetAddress> = n.inetAddresses
            while (addrs.hasMoreElements()) {
                val addr = addrs.nextElement()
                if (!addr.isLoopbackAddress && addr.hostAddress?.contains(':') == false) {
                    return addr.hostAddress
                }
            }
        }
        return null
    }
}
