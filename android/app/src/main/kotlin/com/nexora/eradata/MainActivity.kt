package com.nexora.eradata

import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * FlutterFragmentActivity وليس FlutterActivity: مكتبة البصمة (local_auth)
 * تتطلّب FragmentActivity لعرض نافذة المصادقة، وبدونها لا تعمل البصمة.
 */
class MainActivity : FlutterFragmentActivity() {
    private val waChannel = "nexora/whatsapp"
    private val updateChannel = "nexora/updates"
    private val sfxChannel = "nexora/sfx"

    /** أوامر الزر العائم القادمة من بلاطة الإعدادات السريعة (الستارة). */
    private val overlayChannel = "nexora/overlay"

    /** قناة بصمة الجهاز العتادية الثابتة (ANDROID_ID) لمنع تكرار الأجهزة. */
    private val deviceIdentityChannel = "nexora/device_identity"
    private val waPackages = listOf("com.whatsapp", "com.whatsapp.w4b")
    private var mediaPlayer: android.media.MediaPlayer? = null

    /** قناة فلاتر النشطة — تُستخدم لتبليغ فلاتر بأمر الستارة فوراً. */
    private var overlayMethod: MethodChannel? = null

    /** أمر ستارة معلّق لم يستلمه فلاتر بعد (إقلاع بارد). */
    private var pendingTileAction: Map<String, Any?>? = null

    /** آخر نقرة إشعار خارجي لم تُستهلك بعد: {entityType, entityId}. */
    private var pendingNotifyTap: Map<String, String>? = null

    /** نتيجة طلب إذن نظام معلّقة (تُستوفى في onRequestPermissionsResult). */
    private var pendingPermissionResult: MethodChannel.Result? = null

    /** نتيجة اختيار جهة اتصال من تطبيق جهات الاتصال الرسمي في النظام. */
    private var pendingContactPickResult: MethodChannel.Result? = null

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PERMISSION_REQ_CODE) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == CONTACT_PICK_REQ_CODE) {
            val pending = pendingContactPickResult
            pendingContactPickResult = null
            if (pending == null) return
            if (resultCode != RESULT_OK || data?.data == null) {
                pending.success(null)
                return
            }
            try {
                pending.success(extractPickedContact(data.data!!))
            } catch (_: Exception) {
                pending.success(null)
            }
        }
    }

    private fun startSystemContactPicker(result: MethodChannel.Result) {
        pendingContactPickResult?.success(null)
        pendingContactPickResult = result
        // 1) نفتح منتقي أرقام الهواتف في تطبيق جهات اتصال الهاتف مباشرة
        val phonePickIntent = Intent(
            Intent.ACTION_PICK,
            android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
        )
        try {
            startActivityForResult(phonePickIntent, CONTACT_PICK_REQ_CODE)
            return
        } catch (_: Exception) {}

        // 2) بديل: منتقي جهات الاتصال العام في النظام
        val contactPickIntent = Intent(
            Intent.ACTION_PICK,
            android.provider.ContactsContract.Contacts.CONTENT_URI,
        )
        try {
            startActivityForResult(contactPickIntent, CONTACT_PICK_REQ_CODE)
            return
        } catch (_: Exception) {}

        pendingContactPickResult = null
        result.success(null)
    }

    private fun extractPickedContact(uri: Uri): Map<String, String>? {
        var name = ""
        var phone = ""
        var contactId = ""

        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(
                    android.provider.ContactsContract.Contacts.DISPLAY_NAME
                )
                if (nameIdx >= 0) {
                    name = cursor.getString(nameIdx)?.trim() ?: ""
                }
                val numIdx = cursor.getColumnIndex(
                    android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER
                )
                if (numIdx >= 0) {
                    phone = cursor.getString(numIdx)?.trim() ?: ""
                }
                val cIdIdx = cursor.getColumnIndex(
                    android.provider.ContactsContract.CommonDataKinds.Phone.CONTACT_ID
                )
                val idIdx = cursor.getColumnIndex(
                    android.provider.ContactsContract.Contacts._ID
                )
                contactId = when {
                    cIdIdx >= 0 -> cursor.getString(cIdIdx)?.trim() ?: ""
                    idIdx >= 0 -> cursor.getString(idIdx)?.trim() ?: ""
                    else -> ""
                }
            }
        }

        if (phone.isEmpty() && contactId.isNotEmpty()) {
            try {
                contentResolver.query(
                    android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                    arrayOf(
                        android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER,
                        android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                    ),
                    "${android.provider.ContactsContract.CommonDataKinds.Phone.CONTACT_ID} = ?",
                    arrayOf(contactId),
                    null,
                )?.use { pCursor ->
                    if (pCursor.moveToFirst()) {
                        val nIdx = pCursor.getColumnIndex(
                            android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER
                        )
                        if (nIdx >= 0) {
                            phone = pCursor.getString(nIdx)?.trim() ?: ""
                        }
                        if (name.isEmpty()) {
                            val dIdx = pCursor.getColumnIndex(
                                android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME
                            )
                            if (dIdx >= 0) {
                                name = pCursor.getString(dIdx)?.trim() ?: ""
                            }
                        }
                    }
                }
            } catch (_: Exception) {}
        }

        if (name.isEmpty() && phone.isEmpty()) return null
        return mapOf("name" to name, "phone" to phone)
    }

    companion object {
        private const val PERMISSION_REQ_CODE = 7801
        private const val CONTACT_PICK_REQ_CODE = 7802

        /** نية تشغيل الزر العائم من بلاطة الإعدادات السريعة (الستارة). */
        const val ACTION_QUICK_POS = "com.nexora.almohaseb.QUICK_POS"
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        captureNotifyTap(intent)
        captureTileAction(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureNotifyTap(intent)
        captureTileAction(intent)
    }

    /**
     * يلتقط أمر الستارة: إن كان فلاتر حيّاً نُبلّغه فوراً عبر القناة،
     * ونحفظه معلقاً في كل الأحوال ليأخذه فلاتر عند الإقلاع البارد
     * (الاستدعاء عامل آمن — `show` في فلاتر عملية عاطلة عن التكرار).
     */
    private fun captureTileAction(intent: Intent?) {
        if (intent?.action != ACTION_QUICK_POS) return
        val token = intent.getStringExtra(NotificationHelper.EXTRA_INTENT_TOKEN)
        val needPerm = intent.getBooleanExtra(QuickPosTileService.EXTRA_NEED_PERMISSION, false)
        intent.action = null
        intent.removeExtra(QuickPosTileService.EXTRA_NEED_PERMISSION)
        intent.removeExtra(NotificationHelper.EXTRA_INTENT_TOKEN)
        if (!NotificationHelper.isValidIntentToken(this, token)) return
        val args = mapOf<String, Any?>(
            "permission" to needPerm
        )
        pendingTileAction = args
        try {
            overlayMethod?.invokeMethod("tile", args)
        } catch (_: Exception) { }
    }

    /** يلتقط بيانات الكيان من Intent نقرة الإشعار الخارجي (بعد التحقق من الرمز والنوع والطول). */
    private fun captureNotifyTap(intent: Intent?) {
        val rawType = intent?.getStringExtra("nx_entity_type")
        val rawId = intent?.getStringExtra("nx_entity_id")
        val token = intent?.getStringExtra(NotificationHelper.EXTRA_INTENT_TOKEN)
        intent?.removeExtra("nx_entity_type")
        intent?.removeExtra("nx_entity_id")
        intent?.removeExtra(NotificationHelper.EXTRA_INTENT_TOKEN)
        val type = rawType?.trim() ?: return
        if (type.isEmpty()) return
        if (!NotificationHelper.isValidIntentToken(this, token)) return
        if (!NotificationHelper.isAllowedEntityType(type)) return
        val entityId = rawId?.trim() ?: ""
        if (entityId.length > NotificationHelper.MAX_ENTITY_ID_LEN) return
        if (entityId.any { it == '\u0000' || it == '\r' || it == '\n' }) return
        pendingNotifyTap = mapOf(
            "entityType" to type,
            "entityId" to entityId,
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // قناة بصمة الجهاز العتادية (ANDROID_ID) لتثبيت هوية الهاتف بعد مسح البيانات.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, deviceIdentityChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getAndroidId" -> {
                        try {
                            val androidId = Settings.Secure.getString(
                                contentResolver,
                                Settings.Secure.ANDROID_ID,
                            )?.trim() ?: ""
                            result.success(androidId)
                        } catch (_: Exception) {
                            result.success("")
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // قناة الزر العائم: أوامر بلاطة الستارة + تسليم الأمر المعلّق عند الإقلاع.
        val overlay = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, overlayChannel)
        overlay.setMethodCallHandler { call, result ->
            when (call.method) {
                // فلاتر يسأل عن أمر ستارة معلّق (إقلاع بارد).
                "takeTile" -> {
                    result.success(pendingTileAction)
                    pendingTileAction = null
                }
                else -> result.notImplemented()
            }
        }
        overlayMethod = overlay

        // قناة الأصوات المخصصة/الاهتزاز الطويل/الإشعارات الخارجية بصوت مميز.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, sfxChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // تشغيل ملف صوت من res/raw باسمه (بدون امتداد).
                    "play" -> {
                        val name = call.argument<String>("name") ?: ""
                        result.success(playRaw(name))
                    }
                    // اهتزاز بمدة محددة بالمللي ثانية (1000-2000 عند إنشاء عملية).
                    "vibrate" -> {
                        val ms = (call.argument<Int>("ms") ?: 300).coerceIn(10, 3000)
                        vibrateMs(ms.toLong())
                        result.success(true)
                    }
                    // إشعار نظام خارجي بصوت مخصص مختلف عن صوت النظام الافتراضي.
                    "notify" -> {
                        val title = call.argument<String>("title") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        val sound = call.argument<String>("sound") ?: "nexora_alert"
                        val entityType = call.argument<String>("entityType") ?: ""
                        val entityId = call.argument<String>("entityId") ?: ""
                        result.success(
                            showNotification(title, body, sound, entityType, entityId)
                        )
                    }
                    // يسلّم نقرة الإشعار الخارجي المعلقة لفلاتر (مرة واحدة).
                    "takeNotifyTap" -> {
                        result.success(pendingNotifyTap)
                        pendingNotifyTap = null
                    }
                    // مزامنة جدولة إشعار المبيعات اليومية وإشعار انتهاء الدوام مع منبّه أندرويد.
                    "syncNotifySchedule" -> {
                        val prefs = getSharedPreferences(
                            NotificationHelper.PREFS_NAME, MODE_PRIVATE
                        )
                        prefs.edit()
                            .putString("dbPath", call.argument<String>("dbPath") ?: "")
                            .putString(
                                "workspaceId",
                                call.argument<String>("workspaceId") ?: "default"
                            )
                            .putBoolean(
                                "dailyEnabled",
                                call.argument<Boolean>("dailyEnabled") ?: true
                            )
                            .putInt(
                                "dailyHour",
                                (call.argument<Number>("dailyHour") ?: 0).toInt()
                            )
                            .putInt(
                                "dailyMinute",
                                (call.argument<Number>("dailyMinute") ?: 0).toInt()
                            )
                            .putBoolean(
                                "shiftEnabled",
                                call.argument<Boolean>("shiftEnabled") ?: true
                            )
                            .putInt(
                                "shiftHour",
                                (call.argument<Number>("shiftHour") ?: -1).toInt()
                            )
                            .putInt(
                                "shiftMinute",
                                (call.argument<Number>("shiftMinute") ?: 0).toInt()
                            )
                            .putInt(
                                "activeUserId",
                                (call.argument<Number>("activeUserId") ?: -1).toInt()
                            )
                            .putString(
                                "activeUserName",
                                call.argument<String>("activeUserName") ?: ""
                            )
                            .putString(
                                "deviceId",
                                call.argument<String>("deviceId") ?: ""
                            )
                            .putBoolean(
                                "isManager",
                                call.argument<Boolean>("isManager") ?: true
                            )
                            .putString(
                                "currencySymbol",
                                call.argument<String>("currencySymbol") ?: "ر.ي"
                            )
                            .putInt(
                                "currencyDecimals",
                                (call.argument<Number>("currencyDecimals") ?: 0).toInt()
                            )
                            .putString(
                                "soundName",
                                call.argument<String>("soundName") ?: "nexora_alert"
                            )
                            .apply()
                        NotificationHelper.scheduleDailyAndShiftAlarms(this)
                        result.success(true)
                    }
                    "cancelNotifySchedule" -> {
                        val prefs = getSharedPreferences(
                            NotificationHelper.PREFS_NAME, MODE_PRIVATE
                        )
                        prefs.edit()
                            .putBoolean("dailyEnabled", false)
                            .putBoolean("shiftEnabled", false)
                            .apply()
                        NotificationHelper.scheduleDailyAndShiftAlarms(this)
                        result.success(true)
                    }
                    "consumeNativeFiredDailyDates" -> {
                        val prefs = getSharedPreferences(
                            NotificationHelper.PREFS_NAME, MODE_PRIVATE
                        )
                        val raw = prefs.getString("pending_fired_daily_dates", "") ?: ""
                        prefs.edit().remove("pending_fired_daily_dates").apply()
                        val dates = raw.split(",")
                            .map { it.trim() }
                            .filter { it.isNotEmpty() }
                        result.success(dates)
                    }
                    "canScheduleExactAlarms" -> {
                        result.success(NotificationHelper.canScheduleExactAlarms(this))
                    }
                    "openExactAlarmSettings" -> {
                        val ok = if (android.os.Build.VERSION.SDK_INT >= 31) {
                            launch(
                                Intent(
                                    android.provider.Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                                    Uri.parse("package:$packageName"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            ) || launch(
                                Intent(
                                    android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    Uri.parse("package:$packageName"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                        } else {
                            true
                        }
                        result.success(ok)
                    }
                    "openAppNotificationSettings" -> {
                        val ok = if (android.os.Build.VERSION.SDK_INT >= 26) {
                            launch(
                                Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                    .putExtra(
                                        android.provider.Settings.EXTRA_APP_PACKAGE,
                                        packageName
                                    )
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                        } else {
                            launch(
                                Intent(
                                    android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    Uri.parse("package:$packageName"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                        }
                        result.success(ok)
                    }
                    // إيقاف ومسح الإشعار الدائم للخدمة الخلفية:
                    "keepAlive" -> {
                        getSharedPreferences("nexora_keepalive", MODE_PRIVATE)
                            .edit().putBoolean("enabled", false).apply()
                        KeepAliveService.stop(this)
                        result.success(true)
                    }
                    // هل التطبيق معفى من تحسينات البطارية؟
                    "isBatteryExempt" -> {
                        result.success(
                            if (android.os.Build.VERSION.SDK_INT >= 23) {
                                val pm = getSystemService(POWER_SERVICE)
                                    as android.os.PowerManager
                                pm.isIgnoringBatteryOptimizations(packageName)
                            } else true
                        )
                    }
                    // نافذة النظام الرسمية لطلب الإعفاء من تحسينات البطارية —
                    // إذن نظام حقيقي وليس نافذة مصطنعة من التطبيق.
                    "requestBatteryExempt" -> {
                        result.success(
                            if (android.os.Build.VERSION.SDK_INT >= 23) {
                                launch(
                                    Intent(
                                        android.provider.Settings
                                            .ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                        Uri.parse("package:$packageName"),
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                            } else true
                        )
                    }
                    // طلب إذن نظام حقيقي (نافذة أندرويد الرسمية) باسمه الكامل.
                    "requestSystemPermission" -> {
                        val perm = call.argument<String>("permission") ?: ""
                        if (perm.isEmpty()) {
                            result.success(false)
                        } else if (checkSelfPermission(perm) ==
                            PackageManager.PERMISSION_GRANTED) {
                            result.success(true)
                        } else {
                            pendingPermissionResult?.success(false)
                            pendingPermissionResult = result
                            requestPermissions(arrayOf(perm), PERMISSION_REQ_CODE)
                        }
                    }
                    // هل الإذن ممنوح حالياً؟
                    "hasSystemPermission" -> {
                        val perm = call.argument<String>("permission") ?: ""
                        result.success(
                            perm.isNotEmpty() && checkSelfPermission(perm) ==
                                PackageManager.PERMISSION_GRANTED
                        )
                    }
                    // فتح تطبيق جهات الاتصال الرسمي في الهاتف لاختيار اسم ورقم العميل.
                    "pickContact" -> {
                        startSystemContactPicker(result)
                    }
                    // تسجيل صوتي (رسائل الدردشة): يبدأ التسجيل إلى ملف m4a.
                    "startRecording" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(startAudioRecording(path))
                    }
                    // يوقف التسجيل ويعيد true إن كان الملف صالحاً.
                    "stopRecording" -> result.success(stopAudioRecording())
                    // تشغيل ملف صوتي من مسار كامل (رسالة صوتية مستلمة).
                    "playFile" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(playAudioFile(path))
                    }
                    // إيقاف أي تشغيل جارٍ.
                    "stopPlayback" -> {
                        try { mediaPlayer?.stop(); mediaPlayer?.release() }
                        catch (_: Exception) {}
                        mediaPlayer = null
                        result.success(true)
                    }
                    // فتح ملف (فيديو/مستند...) بتطبيق النظام المناسب.
                    "openFile" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(openFileWithSystem(path))
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, waChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "installed" -> result.success(installedPackages())
                    "send" -> {
                        val phone = call.argument<String>("phone") ?: ""
                        val text = call.argument<String>("text") ?: ""
                        val path = call.argument<String>("path")
                        val pkg = call.argument<String>("package")
                        result.success(send(phone, text, path, pkg))
                    }
                    "systemShare" -> {
                        val phone = call.argument<String>("phone") ?: ""
                        val text = call.argument<String>("text") ?: ""
                        val path = call.argument<String>("path")
                        result.success(systemShare(phone, text, path))
                    }
                    else -> result.notImplemented()
                }
            }

        // قناة التحديث: تدعم كلاً من التحديث المباشر داخل التطبيق والتنزيل المباشر عبر المتصفح.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updateChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // هل سمح المستخدم لهذا التطبيق بتثبيت الحزم؟ (أندرويد 8+)
                    "canInstall" -> result.success(
                        if (android.os.Build.VERSION.SDK_INT >= 26)
                            packageManager.canRequestPackageInstalls()
                        else true
                    )
                    // يفتح إعدادات «تثبيت التطبيقات غير المعروفة» لهذا التطبيق.
                    "openInstallSettings" -> {
                        result.success(
                            if (android.os.Build.VERSION.SDK_INT >= 26) {
                                launch(
                                    Intent(
                                        android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                        Uri.parse("package:$packageName"),
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                            } else true
                        )
                    }
                    // يطلق شاشة تثبيت النظام لملف الـ APK المحدد.
                    "installApk" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(installApk(path))
                    }
                    // تنزيل عبر مدير تنزيلات النظام: يستمر في الخلفية ويستأنف تلقائياً.
                    "startDownload" -> {
                        val url = call.argument<String>("url") ?: ""
                        result.success(startUpdateDownload(url))
                    }
                    // حالة التنزيل الجاري (status/bytes/total/path).
                    "queryDownload" -> {
                        val id = (call.argument<Number>("id") ?: -1L).toLong()
                        result.success(queryUpdateDownload(id))
                    }
                    // إلغاء مهمة تنزيل عالقة في DownloadManager.
                    "cancelDownload" -> {
                        val id = (call.argument<Number>("id") ?: -1L).toLong()
                        result.success(cancelUpdateDownload(id))
                    }
                    // فتح رابط ملف التحديث المباشر في متصفح الويب حصراً (Chrome / المتصفح الافتراضي)
                    // دون السماح لتطبيق GitHub باعتراض الرابط وفتح صفحة المستودع.
                    "openBrowserDownload" -> {
                        val url = call.argument<String>("url") ?: ""
                        result.success(openBrowserDownload(url))
                    }
                    // مسار مجلد الكاش الداخلي للتنزيل المباشر الاحتياطي.
                    "cacheUpdateDir" -> {
                        val dir = File(cacheDir, "updates").apply { mkdirs() }
                        result.success(dir.absolutePath)
                    }
                    // (2026-09-22) يفتح مجلد التنزيلات العام (Download/Nexora)
                    // في مستندات النظام — نقرة إشعار اكتمال التحديث.
                    "openDownloadsFolder" -> result.success(openDownloadsFolder())
                    else -> result.notImplemented()
                }
            }
    }

    // ============ التسجيل الصوتي (رسائل الدردشة) ============

    private var audioRecorder: android.media.MediaRecorder? = null

    /** يبدأ تسجيلاً صوتياً AAC/m4a إلى المسار المحدد. */
    private fun startAudioRecording(path: String): Boolean = try {
        stopAudioRecording()
        val r = if (android.os.Build.VERSION.SDK_INT >= 31) {
            android.media.MediaRecorder(this)
        } else {
            @Suppress("DEPRECATION") android.media.MediaRecorder()
        }
        r.setAudioSource(android.media.MediaRecorder.AudioSource.MIC)
        r.setOutputFormat(android.media.MediaRecorder.OutputFormat.MPEG_4)
        r.setAudioEncoder(android.media.MediaRecorder.AudioEncoder.AAC)
        r.setAudioEncodingBitRate(64000)
        r.setAudioSamplingRate(44100)
        r.setOutputFile(path)
        r.prepare()
        r.start()
        audioRecorder = r
        true
    } catch (e: Exception) {
        audioRecorder = null
        false
    }

    /** يوقف التسجيل الجاري. */
    private fun stopAudioRecording(): Boolean = try {
        audioRecorder?.let { it.stop(); it.release() }
        val had = audioRecorder != null
        audioRecorder = null
        had
    } catch (e: Exception) {
        audioRecorder = null
        false
    }

    /** يشغّل ملفاً صوتياً من مسار كامل (رسالة صوتية مستلمة). */
    private fun playAudioFile(path: String): Boolean = try {
        val f = File(path)
        if (!f.exists()) false else {
            mediaPlayer?.release()
            mediaPlayer = android.media.MediaPlayer().apply {
                setDataSource(path)
                setOnCompletionListener { it.release() }
                prepare()
                start()
            }
            true
        }
    } catch (e: Exception) { false }

    /** يفتح ملفاً بتطبيق النظام المناسب عبر FileProvider. */
    private fun openFileWithSystem(path: String): Boolean = try {
        val src = File(path)
        if (!src.exists()) false else {
            val shared = copyToShared(src)
            val uri = FileProvider.getUriForFile(
                this, "$packageName.fileprovider", shared
            )
            val mime = android.webkit.MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(src.extension.lowercase())
                ?: "*/*"
            launch(
                Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, mime)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )
        }
    } catch (e: Exception) { false }

    /** يشغّل ملف صوت من res/raw فوق أي صوت آخر (بدون مقاطعة الموسيقى طويلاً). */
    private fun playRaw(name: String): Boolean = try {
        val resId = resources.getIdentifier(name, "raw", packageName)
        if (resId == 0) false else {
            mediaPlayer?.release()
            mediaPlayer = android.media.MediaPlayer.create(this, resId)?.apply {
                setAudioAttributes(
                    android.media.AudioAttributes.Builder()
                        .setUsage(android.media.AudioAttributes.USAGE_NOTIFICATION_EVENT)
                        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                setOnCompletionListener { it.release() }
                start()
            }
            mediaPlayer != null
        }
    } catch (e: Exception) { false }

    /** اهتزاز بمدة محددة (يدعم أندرويد الحديث والقديم). */
    private fun vibrateMs(ms: Long) {
        try {
            val vibrator = if (android.os.Build.VERSION.SDK_INT >= 31) {
                val vm = getSystemService(android.content.Context.VIBRATOR_MANAGER_SERVICE)
                    as android.os.VibratorManager
                vm.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                getSystemService(android.content.Context.VIBRATOR_SERVICE)
                    as android.os.Vibrator
            }
            if (android.os.Build.VERSION.SDK_INT >= 26) {
                vibrator.vibrate(
                    android.os.VibrationEffect.createOneShot(
                        ms, android.os.VibrationEffect.DEFAULT_AMPLITUDE
                    )
                )
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(ms)
            }
        } catch (e: Exception) { /* الاهتزاز كمالي */ }
    }

    /**
     * إشعار نظام خارجي بصوت مخصص من res/raw عبر NotificationHelper الموحّد.
     */
    private fun showNotification(
        title: String,
        body: String,
        sound: String,
        entityType: String = "",
        entityId: String = "",
    ): Boolean = NotificationHelper.showNotification(
        context = this,
        title = title,
        body = body,
        sound = sound,
        entityType = entityType,
        entityId = entityId,
    )

    /** (2026-09-22) مجلد التحديثات العام في الهاتف: Download/Nexora. */
    private fun publicUpdateDir(): File = File(
        android.os.Environment.getExternalStoragePublicDirectory(
            android.os.Environment.DIRECTORY_DOWNLOADS
        ),
        "Nexora"
    )

    private fun cancelUpdateDownload(id: Long): Boolean = try {
        val dm = getSystemService(android.content.Context.DOWNLOAD_SERVICE)
            as android.app.DownloadManager
        if (id >= 0) {
            dm.remove(id)
        }
        true
    } catch (_: Exception) { false }

    private val trustedUpdateExactHosts = setOf(
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
        "nexora-broker.web.app",
    )

    private val trustedUpdateHostPathPrefixes = mapOf(
        "iggdigd218-dev.github.io" to "/almohaseb-plus/",
        "github.com" to "/iggdigd218-dev/almohaseb-plus/",
        "raw.githubusercontent.com" to "/iggdigd218-dev/almohaseb-plus/",
        "nexora-broker-default-rtdb.europe-west1.firebasedatabase.app" to "/system/plus/",
    )

    private fun isTrustedUpdateUrl(raw: String): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return false
        if (trimmed.contains('\\') ||
            trimmed.any { it.isWhitespace() || it.code < 0x20 || it.code == 0x7f }
        ) {
            return false
        }
        val lower = trimmed.lowercase()
        if (lower.contains("%2e%2e") || lower.contains("%5c")) return false
        val uri = try { Uri.parse(trimmed) } catch (_: Exception) { return false }
        if (!"https".equals(uri.scheme, ignoreCase = true)) return false
        val authority = uri.encodedAuthority ?: return false
        if (authority.contains('@')) return false
        if (uri.port != -1 && uri.port != 443) return false
        val host = uri.host?.lowercase() ?: return false
        if (host.isEmpty() || host.endsWith('.')) return false
        val segments = try { uri.pathSegments } catch (_: Exception) { return false }
        if (segments.any { it == ".." }) return false
        if (host in trustedUpdateExactHosts) return true
        val prefix = trustedUpdateHostPathPrefixes[host] ?: return false
        val path = uri.path ?: return false
        return path.startsWith(prefix)
    }

    private fun startUpdateDownload(url: String): Long {
        if (!isTrustedUpdateUrl(url)) return -1L
        return try {
        val dm = getSystemService(android.content.Context.DOWNLOAD_SERVICE)
            as android.app.DownloadManager
        try {
            val staleIds = mutableListOf<Long>()
            val c = dm.query(android.app.DownloadManager.Query())
            c?.use {
                val idIdx = it.getColumnIndex(android.app.DownloadManager.COLUMN_ID)
                if (idIdx >= 0) {
                    while (it.moveToNext()) {
                        staleIds.add(it.getLong(idIdx))
                    }
                }
            }
            if (staleIds.isNotEmpty()) {
                dm.remove(*staleIds.toLongArray())
            }
        } catch (_: Exception) {}
        try {
            getExternalFilesDir("updates")?.listFiles()?.forEach { it.delete() }
        } catch (_: Exception) {}
        try {
            File(cacheDir, "updates").listFiles()?.forEach { it.delete() }
        } catch (_: Exception) {}

        val req = android.app.DownloadManager.Request(Uri.parse(url)).apply {
            setTitle("تحديث المحاسب")
            setDescription("جارٍ تنزيل التحديث…")
            setMimeType("application/vnd.android.package-archive")
            setNotificationVisibility(
                android.app.DownloadManager.Request
                    .VISIBILITY_VISIBLE_NOTIFY_COMPLETED
            )
            setAllowedOverMetered(true)
            setAllowedOverRoaming(true)
            setDestinationInExternalFilesDir(
                this@MainActivity,
                "updates",
                "nexora-update.apk"
            )
        }
        dm.enqueue(req)
        } catch (e: Exception) { -1L }
    }

    /**
     * يفتح رابط تنزيل ملف التحديث المباشر في متصفح الويب حصراً (Chrome أو المتصفح الافتراضي)
     * مع منع تطبيق GitHub على أندرويد من اعتراض الرابط وفتح شاشة المستودع.
     */
    private fun openBrowserDownload(url: String): Boolean {
        if (!isTrustedUpdateUrl(url)) return false
        val uri = try { Uri.parse(url.trim()) } catch (_: Exception) { return false }
        val knownBrowsers = listOf(
            "com.android.chrome",
            "com.sec.android.app.sbrowser",
            "com.microsoft.emmx",
            "org.mozilla.firefox",
            "com.brave.browser",
            "com.opera.browser",
            "com.mi.globalbrowser",
            "com.huawei.browser"
        )
        // 1) تحديد حزمة المتصفح الافتراضي الحقيقي عبر رابط محايد (وليس github.com)
        try {
            val probe = Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com")).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
            }
            val resolved = packageManager.resolveActivity(probe, PackageManager.MATCH_DEFAULT_ONLY)
            val defaultPkg = resolved?.activityInfo?.packageName
            if (!defaultPkg.isNullOrBlank() &&
                defaultPkg != "android" &&
                !defaultPkg.contains("github", ignoreCase = true) &&
                !defaultPkg.contains("resolver", ignoreCase = true)
            ) {
                val direct = Intent(Intent.ACTION_VIEW, uri).apply {
                    setPackage(defaultPkg)
                    addCategory(Intent.CATEGORY_BROWSABLE)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (launch(direct)) return true
            }
        } catch (_: Exception) {}

        // 2) تجربة المتصفحات المثبتة المعروفة بالترتيب (Chrome أولاً)
        for (pkg in knownBrowsers) {
            try {
                packageManager.getPackageInfo(pkg, 0)
                val browserIntent = Intent(Intent.ACTION_VIEW, uri).apply {
                    setPackage(pkg)
                    addCategory(Intent.CATEGORY_BROWSABLE)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (launch(browserIntent)) return true
            } catch (_: Exception) {}
        }

        // 3) استعلام كافة تطبيقات المتصفحات واستثناء تطبيق GitHub
        try {
            val probe = Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com")).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
            }
            val activities = packageManager.queryIntentActivities(probe, 0)
            for (info in activities) {
                val pkg = info.activityInfo?.packageName ?: continue
                if (pkg.contains("github", ignoreCase = true)) continue
                val browserIntent = Intent(Intent.ACTION_VIEW, uri).apply {
                    setPackage(pkg)
                    addCategory(Intent.CATEGORY_BROWSABLE)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (launch(browserIntent)) return true
            }
        } catch (_: Exception) {}

        // 4) ملاذ أخير
        return launch(
            Intent(Intent.ACTION_VIEW, uri).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        )
    }

    /**
     * (2026-09-22) يفتح مجلد التنزيلات في مستندات النظام — سلسلة محاولات:
     * مجلد Nexora مباشرة، ثم Downloads، ثم إعدادات التخزين كحل أخير.
     */
    private fun openDownloadsFolder(): Boolean {
        val attempts = listOf(
            "content://com.android.externalstorage.documents/document/primary%3ADownload%2FNexora",
            "content://com.android.externalstorage.documents/tree/primary%3ADownload",
        )
        for (uri in attempts) {
            try {
                val i = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(Uri.parse(uri), "vnd.android.document/directory")
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (launch(i)) return true
            } catch (_: Exception) {}
        }
        return try {
            launch(
                Intent(android.provider.Settings.ACTION_INTERNAL_STORAGE_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        } catch (_: Exception) { false }
    }

    /** حالة تنزيل جارٍ: خريطة {status, bytes, total, path, reason}. */
    private fun queryUpdateDownload(id: Long): Map<String, Any> {
        val out = mutableMapOf<String, Any>(
            "status" to "unknown", "bytes" to 0L, "total" to -1L, "path" to ""
        )
        if (id < 0) return out
        try {
            val dm = getSystemService(android.content.Context.DOWNLOAD_SERVICE)
                as android.app.DownloadManager
            val c = dm.query(android.app.DownloadManager.Query().setFilterById(id))
            c?.use {
                if (!it.moveToFirst()) return out
                val status = it.getInt(
                    it.getColumnIndexOrThrow(android.app.DownloadManager.COLUMN_STATUS)
                )
                out["bytes"] = it.getLong(
                    it.getColumnIndexOrThrow(
                        android.app.DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR
                    )
                )
                out["total"] = it.getLong(
                    it.getColumnIndexOrThrow(
                        android.app.DownloadManager.COLUMN_TOTAL_SIZE_BYTES
                    )
                )
                out["reason"] = it.getInt(
                    it.getColumnIndexOrThrow(android.app.DownloadManager.COLUMN_REASON)
                )
                out["status"] = when (status) {
                    android.app.DownloadManager.STATUS_SUCCESSFUL -> "done"
                    android.app.DownloadManager.STATUS_FAILED -> "failed"
                    android.app.DownloadManager.STATUS_PAUSED -> "paused"
                    android.app.DownloadManager.STATUS_PENDING -> "pending"
                    else -> "running"
                }
                if (status == android.app.DownloadManager.STATUS_SUCCESSFUL) {
                    val priv = File(getExternalFilesDir("updates"), "nexora-update.apk")
                    val pub = File(publicUpdateDir(), "nexora-update.apk")
                    var resolved: File? = when {
                        priv.exists() && priv.canRead() && priv.length() > 0L -> priv
                        pub.exists() && pub.canRead() && pub.length() > 0L -> pub
                        else -> null
                    }
                    if (resolved == null) {
                        try {
                            dm.openDownloadedFile(id)?.use { pfd ->
                                val cacheUpdates = File(cacheDir, "updates").apply { mkdirs() }
                                val dst = File(cacheUpdates, "nexora-update.apk")
                                android.os.ParcelFileDescriptor.AutoCloseInputStream(pfd).use { input ->
                                    dst.outputStream().use { output -> input.copyTo(output) }
                                }
                                if (dst.exists() && dst.length() > 0L) {
                                    resolved = dst
                                }
                            }
                        } catch (_: Exception) {}
                    }
                    if (resolved != null) out["path"] = resolved!!.absolutePath
                }
            }
        } catch (e: Exception) { /* تُعاد "unknown" */ }
        return out
    }

    /** يفتح شاشة تثبيت النظام لملف APK عبر FileProvider (لا تثبيت صامت). */
    private fun installApk(path: String): String {
        val file = File(path)
        if (!file.exists() || file.length() == 0L) return "file_missing"
        val uri: Uri = try {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } catch (e: Exception) {
            return "uri_failed"
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return if (launch(intent)) "ok" else "launch_failed"
    }

    private fun installedPackages(): List<String> =
        waPackages.filter { p ->
            try { packageManager.getPackageInfo(p, 0); true }
            catch (e: PackageManager.NameNotFoundException) { false }
        }

    /**
     * يفتح محادثة الرقم مباشرة داخل واتساب مع الصورة والنص دون تكرار أو نوافذ اختيار متعددة.
     */
    private fun send(phone: String, text: String, path: String?, pkg: String?): String {
        val digits = phone.filter { it.isDigit() }
        if (digits.length < 8) return "bad_phone"

        val target = pkg?.takeIf { it in installedPackages() }
            ?: installedPackages().firstOrNull()
            ?: return "no_whatsapp"

        val file = path?.let { File(it) }
            ?.takeIf { it.exists() && it.length() > 0L }
            ?.let { src -> copyToShared(src) }

        if (file != null) {
            val uri: Uri = try {
                FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            } catch (e: Exception) {
                return "image_failed"
            }

            val jid = "$digits@s.whatsapp.net"
            grantUriPermission(target, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)

            // 1. فتح واتساب المحدد مباشرة مع رقم المحادثة والمرفق
            val withJid = imageIntent(target, uri, text, jid, includeJid = true)
            if (launch(withJid)) return "ok"

            // 2. محاولة عبر ContactPicker للحزمة المحددة
            val direct = imageIntent(target, uri, text, jid, includeJid = true).apply {
                setClassName(target, "com.whatsapp.ContactPicker")
            }
            if (launch(direct)) return "ok"

            // 3. مشاركة الصورة والنص داخل الحزمة المحددة فقط دون تعميم
            val plain = imageIntent(target, uri, text, jid, includeJid = false)
            if (launch(plain)) return "ok"

            return "image_failed"
        }

        return sendTextOnly(digits, text, target)
    }

    /** يبني Intent صورة مع النص المرافق، مع منح واتساب صلاحية قراءة الملف. */
    private fun imageIntent(
        target: String?,
        uri: Uri,
        text: String,
        jid: String,
        includeJid: Boolean,
    ): Intent = Intent(Intent.ACTION_SEND).apply {
        target?.let { setPackage(it) }
        type = "image/*"
        putExtra(Intent.EXTRA_STREAM, uri)
        putExtra(Intent.EXTRA_TEXT, text)
        putExtra(Intent.EXTRA_TITLE, "سند العملية")
        if (includeJid) putExtra("jid", jid)
        clipData = ClipData.newUri(contentResolver, "voucher", uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    }

    private fun sendTextOnly(digits: String, text: String, target: String): String {
        val encoded = Uri.encode(text)
        
        // 1. الرابط المباشر للواجهة البرمجية لواتساب بالحزمة المحددة
        val directApi = Intent(Intent.ACTION_VIEW, Uri.parse("https://api.whatsapp.com/send?phone=$digits&text=$encoded")).apply {
            setPackage(target)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (launch(directApi)) return "ok"

        // 2. المخطط المباشر whatsapp:// بالحزمة المحددة
        val schemeIntent = Intent(Intent.ACTION_VIEW, Uri.parse("whatsapp://send?phone=$digits&text=$encoded")).apply {
            setPackage(target)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (launch(schemeIntent)) return "ok"

        // 3. رابط wa.me المباشر
        val viaLink = Intent(Intent.ACTION_VIEW, Uri.parse("https://wa.me/$digits?text=$encoded")).apply {
            setPackage(target)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (launch(viaLink)) return "ok"

        return "error:تعذّر فتح المحادثة"
    }

    /**
     * يفتح نافذة المشاركة الرسمية للنظام (Android System Chooser) مرفقاً بها
     * صورة السند عالية الدقة ونص الإشعار، مع تضمين نوايا مخصصة لواتساب وتطبيق
     * الرسائل النصية للدخول التلقائي إلى محادثة العميل إن وُجد رقم هاتف، ودون
     * منع نافذة المشاركة إذا لم يكن للعميل رقم.
     */
    private fun systemShare(phone: String, text: String, path: String?): String {
        val digits = phone.filter { it.isDigit() }
        val file = path?.let { File(it) }
            ?.takeIf { it.exists() && it.length() > 0L }
            ?.let { src -> copyToShared(src) }

        val uri: Uri? = if (file != null) {
            try {
                FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            } catch (_: Exception) {
                null
            }
        } else null

        val jid = if (digits.length >= 6) "$digits@s.whatsapp.net" else ""
        val sharedClip = if (uri != null) {
            ClipData.newUri(contentResolver, "voucher", uri)
        } else null

        val baseIntent = Intent(Intent.ACTION_SEND).apply {
            if (uri != null) {
                type = "image/png"
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = sharedClip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            } else {
                type = "text/plain"
            }
            putExtra(Intent.EXTRA_TEXT, text)
            putExtra("sms_body", text)
            putExtra(Intent.EXTRA_TITLE, "سند العملية")
            if (digits.length >= 6) {
                putExtra("jid", jid)
                putExtra("address", digits)
            }
        }

        if (uri != null) {
            try {
                val resInfoList = packageManager.queryIntentActivities(
                    baseIntent,
                    PackageManager.MATCH_DEFAULT_ONLY,
                )
                for (resolveInfo in resInfoList) {
                    val pkgName = resolveInfo.activityInfo?.packageName ?: continue
                    try {
                        grantUriPermission(
                            pkgName,
                            uri,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION,
                        )
                    } catch (_: Exception) {}
                }
            } catch (_: Exception) {}
        }

        val initialIntents = mutableListOf<Intent>()
        if (digits.length >= 6) {
            // نوايا مباشرة لواتساب وواتساب الأعمال للدخول التلقائي إلى شاشة الدردشة مع الصورة والنص
            for (waPkg in installedPackages()) {
                if (uri != null) {
                    try {
                        grantUriPermission(waPkg, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    } catch (_: Exception) {}
                    initialIntents.add(
                        Intent(Intent.ACTION_SEND).apply {
                            setPackage(waPkg)
                            type = "image/png"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            putExtra(Intent.EXTRA_TEXT, text)
                            putExtra(Intent.EXTRA_TITLE, "سند العملية")
                            putExtra("jid", jid)
                            clipData = sharedClip
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                    )
                } else {
                    initialIntents.add(
                        Intent(
                            Intent.ACTION_VIEW,
                            Uri.parse("https://api.whatsapp.com/send?phone=$digits&text=${Uri.encode(text)}"),
                        ).apply {
                            setPackage(waPkg)
                        }
                    )
                }
            }

            // نية مباشرة لتطبيق الرسائل النصية للدخول التلقائي لمحادثة رقم العميل
            try {
                val smsPkg = android.provider.Telephony.Sms.getDefaultSmsPackage(this)
                val smsIntent = Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:$digits")).apply {
                    if (!smsPkg.isNullOrEmpty()) setPackage(smsPkg)
                    putExtra("sms_body", text)
                    putExtra(Intent.EXTRA_TEXT, text)
                    if (uri != null) {
                        putExtra(Intent.EXTRA_STREAM, uri)
                        clipData = sharedClip
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        if (!smsPkg.isNullOrEmpty()) {
                            try {
                                grantUriPermission(smsPkg, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            } catch (_: Exception) {}
                        }
                    }
                }
                initialIntents.add(smsIntent)
            } catch (_: Exception) {}
        }

        val chooser = Intent.createChooser(baseIntent, "مشاركة إشعار وسند العملية").apply {
            if (initialIntents.isNotEmpty()) {
                putExtra(Intent.EXTRA_INITIAL_INTENTS, initialIntents.toTypedArray())
            }
            if (sharedClip != null) {
                clipData = sharedClip
            }
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }

        if (launch(chooser)) return "ok"

        val fallbackChooser = Intent.createChooser(baseIntent, "مشاركة إشعار وسند العملية").apply {
            if (sharedClip != null) {
                clipData = sharedClip
            }
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return if (launch(fallbackChooser)) "ok" else "error"
    }

    private fun launch(intent: Intent): Boolean = try {
        startActivity(intent); true
    } catch (e: Exception) { false }

    /** FileProvider يتطلّب مسارًا معلنًا في file_paths.xml. */
    private fun copyToShared(src: File): File = try {
        val dir = File(cacheDir, "shared").apply { mkdirs() }
        val dst = File(dir, src.name)
        src.copyTo(dst, overwrite = true)
        dst
    } catch (e: Exception) { src }
}
