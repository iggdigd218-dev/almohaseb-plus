package com.nexora.eradata

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Calendar

/**
 * مساعد موحّد لإشعارات النظام وجدولة منبّهات الخلفية (تعمل حتى بعد إغلاق التطبيق).
 */
object NotificationHelper {
    const val PREFS_NAME = "nexora_notify_prefs"
    const val ACTION_DAILY = "com.nexora.almohaseb_plus.ACTION_DAILY_NOTIFY"
    const val ACTION_SHIFT = "com.nexora.almohaseb_plus.ACTION_SHIFT_NOTIFY"
    const val REQ_DAILY_ALARM = 41001
    const val REQ_SHIFT_ALARM = 41002
    const val EXTRA_INTENT_TOKEN = "nx_intent_token"
    private const val KEY_INTENT_TOKEN = "nx_intent_nonce"
    const val MAX_ENTITY_TYPE_LEN = 48
    const val MAX_ENTITY_ID_LEN = 512
    private val PERIODIC_HARVEST_REGEX = Regex("^periodic_harvest_[a-zA-Z0-9_]{1,30}$")
    private val ALLOWED_ENTITY_TYPES = setOf(
        "tx",
        "account",
        "reminder",
        "item",
        "stockMove",
        "itemCategory",
        "item_conflict",
        "voucher",
        "message",
        "conversation",
        "sync",
        "user",
        "work_shift",
        "cloud_alert",
        "daily_harvest",
        "support_chat",
        "subscription",
        "backup",
        "update_download",
    )

    @Synchronized
    fun getOrCreateIntentToken(context: Context): String {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val existing = prefs.getString(KEY_INTENT_TOKEN, null)
        if (existing != null && existing.length == 64 && existing.all {
                it in '0'..'9' || it in 'a'..'f'
            }
        ) {
            return existing
        }
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        val token = bytes.joinToString("") { "%02x".format(it) }
        prefs.edit().putString(KEY_INTENT_TOKEN, token).commit()
        return token
    }

    fun isValidIntentToken(context: Context, candidate: String?): Boolean {
        if (candidate == null || candidate.length != 64) return false
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val expected = prefs.getString(KEY_INTENT_TOKEN, null) ?: return false
        if (expected.length != 64) return false
        return MessageDigest.isEqual(
            expected.toByteArray(Charsets.UTF_8),
            candidate.toByteArray(Charsets.UTF_8),
        )
    }

    fun isAllowedEntityType(type: String): Boolean {
        if (type.isEmpty() || type.length > MAX_ENTITY_TYPE_LEN) return false
        return type in ALLOWED_ENTITY_TYPES || PERIODIC_HARVEST_REGEX.matches(type)
    }

    fun showNotification(
        context: Context,
        title: String,
        body: String,
        sound: String = "nexora_alert",
        entityType: String = "",
        entityId: String = "",
        explicitNotifId: Int? = null,
    ): Boolean = try {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = "nexora_$sound"
        val silent = sound == "silent"
        val soundUri = Uri.parse("android.resource://${context.packageName}/raw/$sound")
        if (Build.VERSION.SDK_INT >= 26) {
            val ch = NotificationChannel(
                channelId,
                if (silent) "تنبيهات المحاسب بلاس (صامتة)" else "تنبيهات المحاسب بلاس",
                if (silent) NotificationManager.IMPORTANCE_LOW else NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "إشعارات المبيعات اليومية والورديات والتنبيهات"
                if (silent) {
                    enableVibration(false)
                    setSound(null, null)
                } else {
                    enableVibration(true)
                    vibrationPattern = longArrayOf(0, 350, 150, 350)
                    setSound(
                        soundUri,
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .build(),
                    )
                }
            }
            nm.createNotificationChannel(ch)
        }

        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            if (entityType.isNotEmpty() && isAllowedEntityType(entityType)) {
                val safeId = if (entityId.length <= MAX_ENTITY_ID_LEN &&
                    entityId.none { it == '\u0000' || it == '\r' || it == '\n' }
                ) {
                    entityId
                } else {
                    ""
                }
                putExtra("nx_entity_type", entityType)
                putExtra("nx_entity_id", safeId)
                putExtra(EXTRA_INTENT_TOKEN, getOrCreateIntentToken(context))
            }
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val reqCode = explicitNotifId ?: ((System.currentTimeMillis() % 100000).toInt())
        val pi = if (launch != null) {
            PendingIntent.getActivity(context, reqCode, launch, piFlags)
        } else {
            null
        }

        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).apply {
                if (!silent) {
                    setSound(soundUri)
                    setVibrate(longArrayOf(0, 350, 150, 350))
                }
            }
        }

        val notification = builder
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setSmallIcon(context.applicationInfo.icon)
            .apply { if (pi != null) setContentIntent(pi) }
            .setAutoCancel(true)
            .build()

        nm.notify(reqCode, notification)
        true
    } catch (_: Exception) {
        false
    }

    fun canScheduleExactAlarms(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 31) return true
        return try {
            val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            am.canScheduleExactAlarms()
        } catch (_: Exception) {
            false
        }
    }

    fun computeNextLocalTriggerMillis(hour: Int, minute: Int): Long {
        val cal = Calendar.getInstance().apply {
            set(Calendar.HOUR_OF_DAY, hour.coerceIn(0, 23))
            set(Calendar.MINUTE, minute.coerceIn(0, 59))
            set(Calendar.SECOND, 3)
            set(Calendar.MILLISECOND, 0)
        }
        val now = System.currentTimeMillis()
        if (cal.timeInMillis <= now) {
            cal.add(Calendar.DAY_OF_YEAR, 1)
        }
        return cal.timeInMillis
    }

    fun scheduleDailyAndShiftAlarms(context: Context) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        val dailyIntent = Intent(context, ScheduledNotifyReceiver::class.java).apply {
            action = ACTION_DAILY
        }
        val dailyPi = PendingIntent.getBroadcast(context, REQ_DAILY_ALARM, dailyIntent, flags)
        am.cancel(dailyPi)

        if (prefs.getBoolean("dailyEnabled", true)) {
            val dHour = prefs.getInt("dailyHour", 0)
            val dMin = prefs.getInt("dailyMinute", 0)
            val triggerAt = computeNextLocalTriggerMillis(dHour, dMin)
            scheduleExactOrIdle(context, am, triggerAt, dailyPi)
        }

        val shiftIntent = Intent(context, ScheduledNotifyReceiver::class.java).apply {
            action = ACTION_SHIFT
        }
        val shiftPi = PendingIntent.getBroadcast(context, REQ_SHIFT_ALARM, shiftIntent, flags)
        am.cancel(shiftPi)

        if (prefs.getBoolean("shiftEnabled", true)) {
            val sHour = prefs.getInt("shiftHour", -1)
            val sMin = prefs.getInt("shiftMinute", 0)
            if (sHour in 0..23) {
                val triggerAt = computeNextLocalTriggerMillis(sHour, sMin)
                scheduleExactOrIdle(context, am, triggerAt, shiftPi)
            }
        }
    }

    private fun scheduleExactOrIdle(
        context: Context,
        am: AlarmManager,
        triggerAtMillis: Long,
        pi: PendingIntent,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= 31 && !am.canScheduleExactAlarms()) {
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, pi)
            } else {
                am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, pi)
            }
        } catch (_: SecurityException) {
            try {
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, pi)
            } catch (_: Exception) {}
        } catch (_: Exception) {}
    }
}
