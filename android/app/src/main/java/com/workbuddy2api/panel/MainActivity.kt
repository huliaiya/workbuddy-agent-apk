package com.workbuddy2api.panel

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.workbuddy2api.panel.data.AppViewModel
import com.workbuddy2api.panel.ui.connect.ConnectScreen
import com.workbuddy2api.panel.ui.shell.AppShell
import com.workbuddy2api.panel.ui.theme.WbTheme

class MainActivity : ComponentActivity() {

    private val notifPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        requestNotificationPermission()
        val startTab = intent?.getIntExtra("tab", 0) ?: 0
        val startMode = intent?.getStringExtra("mode") ?: ""
        setContent { WbRoot(startTab, startMode) }
        // 本包只做「账号 + 中转网关」：DSH 内核、工具链/插件安装、调试 shell 入口一律不启动，
        // 免得在后台触发内核解压或联网装包（那些与本包用途无关）。
    }


    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        if (!granted) runCatching { notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS) }
    }
}

@Composable
private fun WbRoot(startTab: Int, startMode: String) {
    val vm: AppViewModel = viewModel()
    // 回到前台自检：锁屏/后台期间网关若被系统回收（超时、清理、进程被杀），
    // 这里自动拉起并把可能顺延的端口重新挂到会话上，用户不需要手动重连。
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) vm.ensureLocalGateway()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    val session by vm.session.collectAsStateWithLifecycle()
    val repo by vm.repo.collectAsStateWithLifecycle()
    val dark = when (session?.themeMode ?: "dark") {
        "light" -> false
        "system" -> isSystemInDarkTheme()
        else -> true
    }
    // 跟随 App 主题（而不是系统主题）设置状态栏/导航栏图标明暗，避免浅色背景下白字看不见。
    val view = LocalView.current
    SideEffect {
        val window = view.context.findActivity()?.window ?: return@SideEffect
        val controller = WindowCompat.getInsetsController(window, view)
        controller.isAppearanceLightStatusBars = !dark
        controller.isAppearanceLightNavigationBars = !dark
    }
    WbTheme(darkTheme = dark) {
        // 首次打开先讲清楚「开源免费、买了就去退款」，并给出唯一的更新地址：
        // 这个 APK 可以被二次打包后挂在网盘/闲鱼上收「激活费」，用户手里没别的自证渠道。
        val ctx = LocalContext.current
        var showOssNotice by remember { mutableStateOf(!com.workbuddy2api.panel.ui.shell.ossNoticeSeen(ctx)) }
        Box(Modifier.fillMaxSize()) {
            Surface(
                modifier = Modifier.fillMaxSize(),
                color = MaterialTheme.colorScheme.background,
            ) {
                val s = session
                val r = repo
                if (s != null && r != null && s.configured) {
                    AppShell(vm = vm, session = s, repo = r, initialTab = startTab, initialMode = startMode)
                } else {
                    ConnectScreen(vm)
                }
            }
            if (showOssNotice) {
                com.workbuddy2api.panel.ui.shell.OssNoticeDialog {
                    com.workbuddy2api.panel.ui.shell.markOssNoticeSeen(ctx)
                    showOssNotice = false
                }
            }
        }
    }
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
