package com.qingniao.im
import android.Manifest
import android.content.pm.PackageManager
import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.webkit.CookieManager
import org.json.JSONObject
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // vivo/OPPO 等老机型回收 WebView 进程时经常不把内存 Cookie 写回自身数据库，
    // 这里在 App 私有目录再存一份。按账号 namespace 隔离，避免换账号串登录态。
    private val cookieStore by lazy {
        getSharedPreferences("webview_cookie_backup", MODE_PRIVATE)
    }

    // 禁用 Flutter 自动 deep link 处理：
    // Flutter 3.29+ 默认开启 flutter_deeplinking_enabled，App 进程被杀后点击
    // 厂商通道（华为/小米等）离线推送拉起 App 时，intent.data 会被误当成
    // Flutter 路由解析，路由表无对应页面导致打开后白屏。
    override fun shouldHandleDeeplinking(): Boolean {
        return false
    }

    // 直接向当前 Activity 申请通话权限，避免 ROM/插件对永久拒绝的预判阻止首次弹窗。
    private val callRequestCode = 4712
    private var pendingCallPermission: Pair<String, MethodChannel.Result>? = null

    private fun callPermission(name: String?, request: Boolean, result: MethodChannel.Result) {
        val permission = when (name) {
            "mic" -> Manifest.permission.RECORD_AUDIO
            "cam" -> Manifest.permission.CAMERA
            else -> return result.error("invalid", "Unknown permission", null)
        }
        if (Build.VERSION.SDK_INT < 23 || checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            result.success("granted")
        } else if (!request) {
            result.success("denied")
        } else if (pendingCallPermission != null || isFinishing || isDestroyed) {
            result.success("busy")
        } else {
            pendingCallPermission = permission to result
            try {
                requestPermissions(arrayOf(permission), callRequestCode)
            } catch (_: Exception) {
                pendingCallPermission = null
                result.success("denied")
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (requestCode != callRequestCode) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
            return
        }
        val (permission, result) = pendingCallPermission ?: return
        pendingCallPermission = null
        result.success(when {
            Build.VERSION.SDK_INT < 23 || checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED -> "granted"
            grantResults.isEmpty() || shouldShowRequestPermissionRationale(permission) -> "denied"
            else -> "blocked"
        })
    }

    override fun onDestroy() {
        pendingCallPermission?.second?.success("denied")
        pendingCallPermission = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 发现页/H5 登录态持久化：显式接受 Cookie，并在加载完成、切后台时刷盘。
        // 仅依赖 webview_flutter 的第三方 Cookie 设置不够：部分 ROM 的 WebView
        // 进程回收/应用切后台时不会自动及时落盘，会出现“当时登录成功，重进又退出”。
        CookieManager.getInstance().setAcceptCookie(true)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "im_app/webview_storage")
            .setMethodCallHandler { call, result ->
                val args = call.arguments as? Map<*, *>
                val namespace = (args?.get("namespace") as? String)
                    ?.takeIf { it.isNotBlank() } ?: "default"
                val urls = (args?.get("urls") as? List<*>)
                    ?.mapNotNull { it as? String } ?: emptyList()
                when (call.method) {
                    "persist" -> {
                        runOnUiThread {
                            try {
                                CookieManager.getInstance().apply {
                                    setAcceptCookie(true)
                                    flush()
                                }
                                backupCookies(namespace, urls)
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("persist_failed", e.message, null)
                            }
                        }
                    }
                    "restore" -> {
                        runOnUiThread {
                            try {
                                restoreCookies(namespace, urls)
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("restore_failed", e.message, null)
                            }
                        }
                    }
                    "backupStorage" -> {
                        val origin = args?.get("origin") as? String
                        val data = args?.get("data") as? String
                        if (origin.isNullOrBlank() || data.isNullOrBlank()) {
                            result.error("invalid_args", "origin/data required", null)
                        } else {
                            cookieStore.edit()
                                .putString("storage_${namespace}_$origin", data)
                                .commit()
                            result.success(true)
                        }
                    }
                    "restoreStorage" -> {
                        val origin = args?.get("origin") as? String
                        if (origin.isNullOrBlank()) {
                            result.success(null)
                        } else {
                            result.success(cookieStore.getString("storage_${namespace}_$origin", null))
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "im_app/rom")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestCallPermission", "checkCallPermission" ->
                        callPermission(call.arguments as? String, call.method == "requestCallPermission", result)
                    "startCallCapture" -> {
                        val video = call.arguments == true
                        if (Build.VERSION.SDK_INT >= 26 &&
                            checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED &&
                            (!video || checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED)) {
                            try {
                                startForegroundService(Intent(this, CallCaptureService::class.java).putExtra("video", video))
                            } catch (_: Exception) {
                                // 系统拒绝后台启动时，保留前台通话。
                            }
                        }
                        result.success(null)
                    }
                    "stopCallCapture" -> {
                        stopService(Intent(this, CallCaptureService::class.java))
                        result.success(null)
                    }
                    "getRomInfo" -> result.success(
                        mapOf(
                            "manufacturer" to Build.MANUFACTURER,
                            "brand" to Build.BRAND,
                            "model" to Build.MODEL
                        )
                    )
                    // 跳厂商自启动/后台设置页：返回 true=跳到了厂商页，false=退回应用详情页
                    "openAutoStartSettings" -> result.success(openAutoStartSettings())
                    // 电池优化白名单：返回 1=直接授权弹窗 2=电池优化列表页 3=应用详情页
                    "openBatterySettings" -> result.success(openBatterySettings())
                    "openAppDetails" -> {
                        openAppDetails()
                        result.success(true)
                    }
                    // 桌面图标角标（未读红点数字）：各厂商逐一尝试、静默失败
                    "setBadge" -> {
                        val count = (call.arguments as? Number)?.toInt() ?: 0
                        BadgeManager.setBadge(applicationContext, count)
                        result.success(true)
                    }
                    // 静音循环保活：后台循环 -60dB 极低音量音频，让厂商省电策略
                    // 把本应用当「正在播放媒体」而豁免后台冻结（防 WS 心跳被冻结）
                    "startSilentAudio" -> {
                        SilentAudioPlayer.start(applicationContext)
                        result.success(true)
                    }
                    "stopSilentAudio" -> {
                        SilentAudioPlayer.stop()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** 把 WebView 内存 Cookie 备份到 App 私有 SharedPreferences，同步落盘。 */
    private fun backupCookies(namespace: String, urls: List<String>) {
        val key = "cookies_$namespace"
        val merged = try {
            JSONObject(cookieStore.getString(key, "{}") ?: "{}")
        } catch (_: Exception) {
            JSONObject()
        }
        val cm = CookieManager.getInstance()
        for (url in urls) {
            val header = cm.getCookie(url)
            if (!header.isNullOrBlank()) merged.put(url, header)
        }
        // commit() 而非 apply()：老机型进程被强杀时 apply 的异步写盘可能丢失。
        cookieStore.edit().putString(key, merged.toString()).commit()
        cm.flush()
    }

    /** 首屏加载前恢复备份 Cookie；已有同名 Cookie 不覆盖，避免冲掉服务器刚下发的新值。 */
    private fun restoreCookies(namespace: String, urls: List<String>) {
        val cm = CookieManager.getInstance()
        cm.setAcceptCookie(true)
        val raw = cookieStore.getString("cookies_$namespace", "{}") ?: "{}"
        val saved = try {
            JSONObject(raw)
        } catch (_: Exception) {
            return
        }
        val keys = saved.keys()
        while (keys.hasNext()) {
            val url = keys.next()
            // 本次已知的 URL 优先；历史 URL 也恢复，防止后台配置暂时变化。
            restoreCookieHeader(url, saved.optString(url, ""))
        }
        for (url in urls) {
            val header = cm.getCookie(url)
            if (!header.isNullOrBlank()) saved.put(url, header)
        }
        cm.flush()
    }

    private fun restoreCookieHeader(url: String, header: String) {
        if (url.isBlank() || header.isBlank()) return
        val cm = CookieManager.getInstance()
        val existing = cm.getCookie(url).orEmpty()
            .split(";")
            .mapNotNull { pair ->
                val name = pair.substringBefore("=").trim()
                name.takeIf { it.isNotEmpty() }
            }
            .toSet()
        for (pair in header.split(";")) {
            val value = pair.trim()
            if (value.isEmpty() || !value.contains("=")) continue
            val name = value.substringBefore("=").trim()
            if (name.isEmpty() || existing.contains(name)) continue
            // 不保留 Expires：备份只保存 Cookie 名值，恢复时重新给一年有效期。
            cm.setCookie(url, "$value; Path=/; Max-Age=31536000")
            if (url.startsWith("https://")) {
                cm.setCookie(url, "$value; Path=/; Secure; SameSite=None; Max-Age=31536000")
            }
        }
    }

    override fun onPause() {
        // 不等页面销毁再保存：用户按 Home/切换应用时立即持久化 WebView Cookie。
        try {
            CookieManager.getInstance().flush()
        } catch (_: Exception) {
        }
        super.onPause()
    }

    override fun onStop() {
        try {
            CookieManager.getInstance().apply {
                setAcceptCookie(true)
                flush()
            }
        } catch (_: Exception) {
        }
        super.onStop()
    }

    /** 各厂商 ROM 的自启动/后台管理页组件（逐个尝试，命中即跳） */
    private fun autoStartCandidates(manufacturer: String): List<Pair<String, String>> = when {
        listOf("xiaomi", "redmi", "poco").any { manufacturer.contains(it) } -> listOf(
            "com.miui.securitycenter" to
                "com.miui.permcenter.autostart.AutoStartManagementActivity"
        )
        manufacturer.contains("honor") -> listOf(
            "com.hihonor.systemmanager" to
                "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            "com.hihonor.systemmanager" to
                "com.hihonor.systemmanager.appcontrol.activity.StartupAppControlActivity"
        )
        manufacturer.contains("huawei") -> listOf(
            "com.huawei.systemmanager" to
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            "com.huawei.systemmanager" to
                "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity"
        )
        listOf("oppo", "realme", "oneplus").any { manufacturer.contains(it) } -> listOf(
            "com.coloros.safecenter" to
                "com.coloros.safecenter.permission.startup.StartupAppListActivity",
            "com.coloros.safecenter" to
                "com.coloros.safecenter.startupapp.StartupAppListActivity",
            "com.oppo.safe" to
                "com.oppo.safe.permission.startup.StartupAppListActivity"
        )
        listOf("vivo", "iqoo").any { manufacturer.contains(it) } -> listOf(
            "com.vivo.permissionmanager" to
                "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
            "com.iqoo.secure" to
                "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager",
            "com.iqoo.secure" to
                "com.iqoo.secure.safeguard.PurviewTabActivity"
        )
        manufacturer.contains("samsung") -> listOf(
            "com.samsung.android.lool" to
                "com.samsung.android.sm.battery.ui.BatteryActivity"
        )
        else -> emptyList()
    }

    private fun openAutoStartSettings(): Boolean {
        val manufacturer = Build.MANUFACTURER.lowercase()
        for ((pkg, cls) in autoStartCandidates(manufacturer)) {
            try {
                val intent = Intent().setComponent(ComponentName(pkg, cls))
                startActivity(intent)
                return true
            } catch (_: Exception) {
                // 组件不存在/被禁：试下一个
            }
        }
        openAppDetails()
        return false
    }

    private fun openAppDetails() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", packageName, null)
                )
            )
        } catch (_: Exception) {
        }
    }

    /**
     * 打开电池优化白名单设置，三级 fallback：
     *   1. ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS：直接弹"允许忽略电池优化？"授权框
     *      （需要 REQUEST_IGNORE_BATTERY_OPTIMIZATIONS 权限；部分 ROM 如 MIUI 可能禁用）
     *   2. ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS：系统"电池优化"列表页，
     *      用户需切「所有应用」→ 找到本应用 → 选「不允许」
     *   3. 应用详情页兜底
     * 返回实际打开的层级：1=授权弹窗 2=列表页 3=应用详情
     */
    private fun openBatterySettings(): Int {
        // 层级 1：直接授权弹窗（需要 manifest 权限，缺权限会 SecurityException）
        try {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")
                )
            )
            return 1
        } catch (_: Exception) {
        }
        // 层级 2：电池优化列表页（全部应用列表，手动选"不允许"）
        try {
            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            return 2
        } catch (_: Exception) {
        }
        // 层级 3：应用详情页
        openAppDetails()
        return 3
    }
}
