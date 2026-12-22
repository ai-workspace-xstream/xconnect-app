package plus.svc.xconnect

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private var pendingBrowserSignIn: MethodChannel.Result? = null
    private var browserSignInLaunched = false

    companion object {
        private val ALLOWED_OAUTH_PATHS = listOf(
            "/api/auth/oauth/mobile/google",
            "/api/auth/oauth/mobile/github",
            "/api/auth/oauth/mobile/apple",
        )
    }

    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) PacketTunnelController.refreshVpnNotification(this)
        }

    private val vpnPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            val granted = result.resultCode == Activity.RESULT_OK
            android.util.Log.i(
                "XConnectPacketTunnel",
                "vpn consent result: code=${result.resultCode} granted=$granted"
            )
            if (PacketTunnelController.onVpnPermissionResult(this, granted) == "start_submitted") {
                offerVpnNotifications()
            }
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "plus.svc.xconnect/native"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "savePacketTunnelProfile" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    result.success(PacketTunnelController.saveProfile(this, args))
                }
                "startPacketTunnel" -> {
                    val args = call.arguments as? Map<*, *>
                    val status = PacketTunnelController.start(this, args) { intent ->
                        vpnPermissionLauncher.launch(intent)
                    }
                    result.success(status)
                    if (status == "start_submitted") {
                        offerVpnNotifications()
                    }
                }
                "stopPacketTunnel" -> result.success(PacketTunnelController.stop(this))
                "getPacketTunnelStatus" -> result.success(PacketTunnelController.status(this))
                "getPacketTunnelMetrics" ->
                    result.success(PacketTunnelController.metrics(this))
                "getVpnConsentState" ->
                    result.success(PacketTunnelController.vpnConsentState(this))
                "openVpnSettings" -> result.success(openVpnSettings())
                "browserSignIn" -> startBrowserSignIn(call.arguments as? String, result)
                "startNodeService", "stopNodeService", "performAction" -> result.success("Android not supported")
                "checkNodeStatus" -> result.success(false)
                else -> result.notImplemented()
            }
        }
    }

    private fun offerVpnNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) return

        val preferences = getPreferences(MODE_PRIVATE)
        if (preferences.getBoolean("vpn_notification_permission_requested", false)) return
        preferences.edit().putBoolean("vpn_notification_permission_requested", true).apply()
        notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
    }

    private fun startBrowserSignIn(rawUrl: String?, result: MethodChannel.Result) {
        if (rawUrl.isNullOrEmpty() || pendingBrowserSignIn != null) {
            result.error("browser_failed", null, null)
            return
        }
        val uri = try {
            Uri.parse(rawUrl)
        } catch (_: Throwable) {
            result.error("browser_failed", null, null)
            return
        }
        if (uri.scheme != "https" ||
            uri.host != "accounts.svc.plus" ||
            uri.userInfo != null ||
            uri.port != -1 ||
            uri.path !in ALLOWED_OAUTH_PATHS
        ) {
            result.error("browser_failed", null, null)
            return
        }
        pendingBrowserSignIn = result
        browserSignInLaunched = true
        try {
            startActivity(Intent(Intent.ACTION_VIEW, uri))
        } catch (_: Throwable) {
            pendingBrowserSignIn = null
            browserSignInLaunched = false
            result.error("browser_failed", null, null)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val data = intent.data
        if (intent.action == Intent.ACTION_VIEW &&
            data != null &&
            data.scheme == "plus.svc.xconnect.auth" &&
            data.host == "oauth" &&
            data.path == "/callback"
        ) {
            val pending = pendingBrowserSignIn
            pendingBrowserSignIn = null
            browserSignInLaunched = false
            pending?.success(data.toString())
        }
    }

    override fun onResume() {
        super.onResume()
        if (browserSignInLaunched && pendingBrowserSignIn != null) {
            window.decorView.post {
                if (browserSignInLaunched && pendingBrowserSignIn != null) {
                    val pending = pendingBrowserSignIn
                    pendingBrowserSignIn = null
                    browserSignInLaunched = false
                    pending?.success(null)
                }
            }
        }
    }

    override fun onDestroy() {
        val pending = pendingBrowserSignIn
        pendingBrowserSignIn = null
        browserSignInLaunched = false
        pending?.success(null)
        super.onDestroy()
    }

    private fun openVpnSettings(): String {
        return try {
            startActivity(
                Intent(Settings.ACTION_VPN_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )
            "opened"
        } catch (t: Throwable) {
            "failed: ${t.message ?: "unknown_error"}"
        }
    }
}
