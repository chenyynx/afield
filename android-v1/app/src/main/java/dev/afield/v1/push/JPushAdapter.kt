package dev.afield.v1.push

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.util.Log
import dev.afield.v1.BuildConfig
import dev.afield.v1.core.push.PushNotificationDestination
import dev.afield.v1.core.push.PushPayloadParser
import dev.afield.v1.core.push.PushTokenProvider

/**
 * Registers Android notification channels matching `server-v1/afield_control/infra/push/payload.py`:
 * - `afield_alerts`: high-priority approval requests & errors
 * - `afield_activity`: default-priority agent activity updates
 */
object NotificationChannels {
    const val CHANNEL_ALERTS = "afield_alerts"
    const val CHANNEL_ACTIVITY = "afield_activity"

    fun ensureCreated(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val alerts = NotificationChannel(
            CHANNEL_ALERTS,
            "审批与异常提醒",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Agent 等待确认审批或任务出错时的高优先级提醒"
        }
        val activity = NotificationChannel(
            CHANNEL_ACTIVITY,
            "任务动态",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Agent 任务完成与一般活动通知"
        }
        manager.createNotificationChannel(alerts)
        manager.createNotificationChannel(activity)
    }
}

/**
 * Pluggable, privacy-consent-gated JPush adapter.
 *
 * Compliance invariant: JPush SDK is NEVER initialized inside `Application.onCreate()`.
 * [activateAfterConsent] is only invoked by [dev.afield.v1.core.push.PushCoordinator]
 * after the user accepts privacy terms, signs in, and `GET /push/config` reports `android_route == "jpush"`.
 * When `BuildConfig.JPUSH_APP_KEY` is blank or the JPush SDK AAR is not bundled, degrades cleanly to NoOp.
 */
class AndroidJPushTokenProvider(private val appContext: Context) : PushTokenProvider {
    @Volatile private var initialized = false

    private val jpushClass: Class<*>? by lazy {
        runCatching { Class.forName("cn.jpush.android.api.JPushInterface") }.getOrNull()
    }

    override val isConfigured: Boolean
        get() = BuildConfig.JPUSH_APP_KEY.isNotBlank() && jpushClass != null

    @Synchronized
    override fun activateAfterConsent(): String? {
        if (!isConfigured) return null
        val cls = jpushClass ?: return null
        return try {
            if (!initialized) {
                // Call JPushInterface.init(Context) lazily after explicit user consent.
                cls.getMethod("init", Context::class.java).invoke(null, appContext)
                initialized = true
                Log.i(TAG, "JPush initialized after privacy consent")
            }
            currentRegistrationId()
        } catch (err: Throwable) {
            Log.w(TAG, "Failed to initialize JPush SDK: ${err.message}")
            null
        }
    }

    override fun currentRegistrationId(): String? {
        if (!initialized) return null
        val cls = jpushClass ?: return null
        return runCatching {
            cls.getMethod("getRegistrationID", Context::class.java)
                .invoke(null, appContext) as? String
        }.getOrNull()?.trim()?.takeIf { it.isNotEmpty() }
    }

    companion object {
        private const val TAG = "AfieldV3Push"

        /** Extracts deep-link target from a notification launch [Intent] (supports JPush `afield_*` extras). */
        fun parseIntent(intent: Intent?): PushNotificationDestination? {
            val bundle = intent?.extras ?: return null
            val map = buildMap<String, Any?> {
                for (key in bundle.keySet()) {
                    @Suppress("DEPRECATION")
                    put(key, bundle.get(key))
                }
            }
            return PushPayloadParser.parse(map)
        }
    }
}
