package com.workbuddy2api.panel.gateway

import android.content.Context
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Collections

/** 内置网关的运行状态。 */
sealed interface GatewayStatus {
    /** 未启动。 */
    data object Stopped : GatewayStatus

    /** 正在解压/启动/等待健康检查。 */
    data class Starting(val message: String) : GatewayStatus

    /** 正在 `[host]:[port]` 上提供服务；host 由配置里的 `listen` 决定（见 [GatewayAddress]）。 */
    data class Running(val port: Int, val apiKey: String) : GatewayStatus

    /** 启动失败（二进制缺失、端口占用、进程退出等）。 */
    data class Failed(val message: String) : GatewayStatus
}

/**
 * 网关地址推导：界面文案 / 前台服务通知 / DSH 模型提供方提示共用。
 *
 * 为什么不能写死 `127.0.0.1:7863`：`config.json` 里的 `listen` 允许被改成 `0.0.0.0` 或局域网 IP
 * （只有首次生成的默认值才是回环地址，见 [LocalGatewayManager]），写死回环的话，用户把网关改成
 * 监听局域网之后，界面仍只显示本机回环地址——既看不到真实地址，也无从判断别的设备该访问哪个。
 * 这里统一按「运行端口优先 → host 取自配置 → 通配映射到本机局域网 IP → 最后才回落 127.0.0.1」推导。
 */
object GatewayAddress {
    const val LOOPBACK: String = "127.0.0.1"
    const val DEFAULT_PORT: Int = 7863

    /** 通配监听（`0.0.0.0` / `::` / 空 host / `*`）：网关对包括局域网在内的所有网卡生效。 */
    fun isWildcard(host: String): Boolean {
        val h = host.trim()
        return h.isEmpty() || h == "0.0.0.0" || h == "::" || h == "[::]" || h == "*"
    }

    /** 配置里 `listen` 的 host:port（通配保持原样）；文件不存在或解析失败返回 null。 */
    fun listen(context: Context): Pair<String, Int>? = runCatching {
        val file = File(LocalGatewayManager.get(context).workDir(), "config.json")
        if (!file.isFile) return@runCatching null
        val raw = Json.parseToJsonElement(file.readText()).jsonObject["listen"]
            ?.jsonPrimitive?.contentOrNull?.trim()
        if (raw.isNullOrEmpty()) return@runCatching null
        val idx = raw.lastIndexOf(':')
        if (idx < 0) return@runCatching null
        val port = raw.substring(idx + 1).toIntOrNull() ?: return@runCatching null
        if (port <= 0 || port > 65535) return@runCatching null
        var host = raw.substring(0, idx)
        if (host.startsWith("[") && host.endsWith("]")) host = host.substring(1, host.length - 1)
        host to port
    }.getOrNull()

    /** 配置里 `listen` 的 host（可能是通配）；读不到返回 null。 */
    fun listenHost(context: Context): String? = listen(context)?.first

    /**
     * 本机局域网 IPv4：优先 wlan/eth/ap 网卡，其次其它已启用网卡；跳过回环与链路本地地址。
     * 未连 Wi-Fi（或只有蜂窝网）时可能返回 null，调用方需自己回落。
     */
    fun lanIpv4(): String? {
        val preferred = ArrayList<String>()
        val others = ArrayList<String>()
        runCatching {
            val all = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            for (nif in Collections.list(all)) {
                val up = runCatching { nif.isUp }.getOrDefault(false)
                val loop = runCatching { nif.isLoopback }.getOrDefault(true)
                if (!up || loop) continue
                val name = nif.name.orEmpty()
                val isPreferred = name.startsWith("wlan") || name.startsWith("eth") || name.startsWith("ap")
                for (addr in Collections.list(nif.inetAddresses)) {
                    val ip = addr as? Inet4Address ?: continue
                    if (ip.isLoopbackAddress || ip.isLinkLocalAddress) continue
                    val text = ip.hostAddress ?: continue
                    if (isPreferred) preferred.add(text) else others.add(text)
                }
            }
        }
        return preferred.firstOrNull() ?: others.firstOrNull()
    }

    /** 展示 / 连接用的 host：通配就换成局域网 IP，取不到再回落 127.0.0.1。 */
    fun host(context: Context, configuredHost: String? = null): String {
        val h = (configuredHost ?: listenHost(context))?.trim()
        if (h.isNullOrEmpty() || isWildcard(h)) return lanIpv4() ?: LOOPBACK
        return h
    }

    /** `host:port`，IPv6 字面量补方括号（拼 URL 与展示都要用）。 */
    fun authority(host: String, port: Int): String {
        val h = host.trim()
        return if (h.contains(':')) "[$h]:$port" else "$h:$port"
    }

    /** 当前网关的 `host:port`：运行中的端口优先，其次配置里的端口，最后默认 7863。 */
    fun authorityOf(context: Context, runningPort: Int? = null): String {
        val cfg = listen(context)
        val port = runningPort ?: cfg?.second ?: DEFAULT_PORT
        return authority(host(context, cfg?.first), port)
    }

    /** 当前网关的 Base URL（不含 `/v1`）。 */
    fun baseUrl(context: Context, runningPort: Int? = null): String =
        "http://" + authorityOf(context, runningPort)

    /**
     * App **自己**连网关用的 Base URL（不含 `/v1`）。
     *
     * 与 [baseUrl] 的区别：同机进程之间优先走回环——通配监听时回环一定可达，走局域网 IP 反而
     * 可能被 ROM 的联网策略或 Wi-Fi/蜂窝切换打断；只有配置指定了**非回环的具体 host**
     * （如 `192.168.1.10:7863`，此时网关只绑该地址、回环不可达）时才必须用配置里的 host。
     *
     * 注意：本文件之外的会话挂载仍写死 `http://127.0.0.1:$port`，所以 `listen` 填成具体局域网 IP
     * 时 App 自身会连不上；接这里替换掉那处拼接才能真正「改监听就可用」。
     */
    fun dialBaseUrl(context: Context, runningPort: Int? = null): String {
        val cfg = listen(context)
        val port = runningPort ?: cfg?.second ?: DEFAULT_PORT
        val h = cfg?.first?.trim()
        val hostPart = if (h.isNullOrEmpty() || isWildcard(h) || h == "localhost") LOOPBACK else h
        return "http://" + authority(hostPart, port)
    }

    /**
     * 局域网里**其他设备**可以访问的 Base URL（不含 `/v1`）。
     *
     * 只监听回环时返回 null：此时没有可分享的地址，不能给用户看一个别的设备连不上的 URL。
     */
    fun sharedBaseUrl(context: Context, runningPort: Int? = null): String? {
        val h = listenHost(context) ?: return null
        if (!isWildcard(h) && (h == LOOPBACK || h == "localhost")) return null
        return baseUrl(context, runningPort)
    }
}
