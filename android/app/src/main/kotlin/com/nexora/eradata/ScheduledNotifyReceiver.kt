package com.nexora.eradata

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import java.io.File
import java.text.DecimalFormat
import java.text.DecimalFormatSymbols
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/**
 * مستقبل منبّهات الخلفية لإشعار المبيعات اليومية وإشعار نهاية الدوام/الوردية
 * حتى عند إغلاق التطبيق تماماً أو إعادة تشغيل الجهاز.
 */
class ScheduledNotifyReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_BOOT_COMPLETED -> {
                NotificationHelper.scheduleDailyAndShiftAlarms(context)
            }
            NotificationHelper.ACTION_DAILY -> {
                handleDailyAlarm(context)
                NotificationHelper.scheduleDailyAndShiftAlarms(context)
            }
            NotificationHelper.ACTION_SHIFT -> {
                handleShiftAlarm(context)
                NotificationHelper.scheduleDailyAndShiftAlarms(context)
            }
        }
    }

    private fun handleDailyAlarm(context: Context) {
        val prefs = context.getSharedPreferences(NotificationHelper.PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean("dailyEnabled", true)) return
        val dbPath = prefs.getString("dbPath", "")?.trim() ?: ""
        if (dbPath.isEmpty() || !File(dbPath).exists()) return

        val dHour = prefs.getInt("dailyHour", 0)
        val isManager = prefs.getBoolean("isManager", true)
        val activeUserId = prefs.getInt("activeUserId", -1)
        val activeUserName = prefs.getString("activeUserName", "")?.trim() ?: ""
        val deviceId = prefs.getString("deviceId", "")?.trim() ?: ""
        val symbol = prefs.getString("currencySymbol", "ر.ي") ?: "ر.ي"
        val decimals = prefs.getInt("currencyDecimals", 0)
        val sound = prefs.getString("soundName", "nexora_alert") ?: "nexora_alert"

        val cal = Calendar.getInstance()
        if (dHour < 4) {
            cal.add(Calendar.DAY_OF_YEAR, -1)
        }
        val dateKey = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(cal.time)
        val roleKey = if (isManager) "manager" else "member"
        val dedupKey = "fired_daily_${dateKey}_$roleKey"
        if (prefs.getBoolean(dedupKey, false)) return

        var db: SQLiteDatabase? = null
        try {
            db = SQLiteDatabase.openDatabase(dbPath, null, SQLiteDatabase.OPEN_READONLY)

            var itemsCount = 0
            db.rawQuery(
                "SELECT COUNT(*) FROM items WHERE COALESCE(archived,0)=0 AND COALESCE(is_deleted,0)=0 AND COALESCE(deleted_at,'')=''",
                null,
            ).use { c ->
                if (c.moveToFirst()) itemsCount = c.getInt(0)
            }
            if (itemsCount <= 0) return

            val txDeviceMap = HashMap<Int, String>()
            if (!isManager) {
                db.rawQuery(
                    "SELECT entity_id, device_id FROM operations WHERE entity_type = 'tx'",
                    null,
                ).use { c ->
                    while (c.moveToNext()) {
                        val tid = c.getString(0)?.toIntOrNull()
                        val did = c.getString(1)?.trim() ?: ""
                        if (tid != null && did.isNotEmpty()) {
                            txDeviceMap[tid] = did
                        }
                    }
                }
            }

            var defCode = "YER"
            val curRates = HashMap<String, Double>()
            try {
                db.rawQuery("SELECT value FROM settings WHERE key = 'defaultCurrency' LIMIT 1", null).use { c ->
                    if (c.moveToFirst()) {
                        val v = c.getString(0)?.trim()?.uppercase(Locale.US) ?: ""
                        if (v.isNotEmpty()) defCode = v
                    }
                }
                db.rawQuery("SELECT code, rate FROM currencies", null).use { c ->
                    while (c.moveToNext()) {
                        val code = c.getString(0)?.trim()?.uppercase(Locale.US) ?: ""
                        val rate = c.getDouble(1)
                        if (code.isNotEmpty() && rate > 0.0) curRates[code] = rate
                    }
                }
            } catch (_: Exception) {}

            var totalSales = 0.0
            var invoiceCount = 0
            val localDayFmt = SimpleDateFormat("yyyy-MM-dd", Locale.US)

            db.rawQuery(
                """
                SELECT id, type, amount, account_kind, description, notes, category,
                       doc_kind, created_by_user_id, cashier_name, date, created_at,
                       currency, rate
                FROM transactions
                WHERE COALESCE(deleted_at,'') = '' AND status != 'cancelled'
                """.trimIndent(),
                null,
            ).use { c ->
                while (c.moveToNext()) {
                    val txId = c.getInt(0)
                    val type = c.getString(1)?.trim() ?: ""
                    val rawAmount = c.getDouble(2)
                    val accKind = c.getString(3)?.trim() ?: "customer"
                    val desc = c.getString(4)?.trim() ?: ""
                    val notes = c.getString(5) ?: ""
                    val cat = c.getString(6)?.trim() ?: ""
                    val docKind = c.getString(7)?.trim() ?: ""
                    val creatorId = if (c.isNull(8)) -1 else c.getInt(8)
                    val cashierName = c.getString(9)?.trim() ?: ""
                    val rawDate = c.getString(10)?.trim().takeIf { !it.isNullOrEmpty() }
                        ?: (c.getString(11)?.trim() ?: "")
                    val txCur = c.getString(12)?.trim()?.uppercase(Locale.US) ?: defCode
                    val txRate = if (c.isNull(13)) 1.0 else c.getDouble(13)

                    if (docKind == "purchase" || docKind == "purchase_payment") continue
                    if (desc.startsWith("دفعة مقدمة من فاتورة")) continue

                    if (!isManager) {
                        var inScope = false
                        if (activeUserId > 0 && creatorId == activeUserId) {
                            inScope = true
                        } else if (txDeviceMap.containsKey(txId)) {
                            inScope = deviceId.isNotEmpty() && txDeviceMap[txId] == deviceId
                        } else if (cashierName.isNotEmpty() && activeUserName.isNotEmpty()) {
                            inScope = cashierName == activeUserName
                        } else if (creatorId <= 0) {
                            inScope = true
                        }
                        if (!inScope) continue
                    }

                    val txDayKey = parseToLocalDateKey(rawDate, localDayFmt) ?: continue
                    if (txDayKey != dateKey) continue

                    val isRet = desc.startsWith("مرتجع ") ||
                        cat == "مرتجع مبيعات" ||
                        notes.contains("[ORIG_TX:")
                    val isSale = !isRet &&
                        (type == "revenue" || (type == "debit" && accKind != "supplier"))
                    if (!isSale && !isRet) continue

                    val amount = convertAmountToDefault(rawAmount, txCur, txRate, defCode, curRates)
                    if (isSale) {
                        totalSales += amount
                        invoiceCount++
                    } else if (isRet) {
                        totalSales -= amount
                    }
                }
            }

            if (totalSales <= 0.0 || invoiceCount <= 0) return

            val amountFormatted = "${formatMoney(totalSales, decimals)} $symbol"
            val scopeLabel = if (isManager) "مبيعات اليوم" else "حصيلة مبيعاتك اليوم"
            val title = "إجمالي مبيعاتك اليومية"
            val body = "ملخص $scopeLabel ($dateKey) بلغ $amountFormatted عبر $invoiceCount عملية."

            val shown = NotificationHelper.showNotification(
                context = context,
                title = title,
                body = body,
                sound = sound,
                entityType = "daily_harvest",
                entityId = dateKey,
                explicitNotifId = 9101,
            )
            if (shown) {
                val existingPending = prefs.getString("pending_fired_daily_dates", "") ?: ""
                val merged = existingPending.split(",")
                    .map { it.trim() }
                    .filter { it.isNotEmpty() }
                    .toMutableSet()
                merged.add(dateKey)
                prefs.edit()
                    .putBoolean(dedupKey, true)
                    .putString("pending_fired_daily_dates", merged.joinToString(","))
                    .apply()
            }
        } catch (_: Exception) {
        } finally {
            try {
                db?.close()
            } catch (_: Exception) {}
        }
    }

    private fun handleShiftAlarm(context: Context) {
        val prefs = context.getSharedPreferences(NotificationHelper.PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean("shiftEnabled", false)) return
        val dbPath = prefs.getString("dbPath", "")?.trim() ?: ""
        if (dbPath.isEmpty() || !File(dbPath).exists()) return

        val wsId = prefs.getString("workspaceId", "default") ?: "default"
        val deviceId = prefs.getString("deviceId", "")?.trim() ?: ""
        val activeUserName = prefs.getString("activeUserName", "")?.trim() ?: ""
        val symbol = prefs.getString("currencySymbol", "ر.ي") ?: "ر.ي"
        val decimals = prefs.getInt("currencyDecimals", 0)
        val sound = prefs.getString("soundName", "nexora_alert") ?: "nexora_alert"

        var db: SQLiteDatabase? = null
        try {
            db = SQLiteDatabase.openDatabase(dbPath, null, SQLiteDatabase.OPEN_READONLY)
            var shiftId = -1
            var shiftUserName = activeUserName
            var shiftUserId = -1
            var openedAt = ""
            var notifiedAt = ""

            db.rawQuery(
                """
                SELECT id, user_id, user_name, opened_at, notified_at
                FROM work_shifts
                WHERE workspace_id = ? AND device_id = ? AND status = 'open'
                ORDER BY id DESC LIMIT 1
                """.trimIndent(),
                arrayOf(wsId, deviceId),
            ).use { c ->
                if (c.moveToFirst()) {
                    shiftId = c.getInt(0)
                    shiftUserId = if (c.isNull(1)) -1 else c.getInt(1)
                    shiftUserName = c.getString(2)?.trim().takeIf { !it.isNullOrEmpty() }
                        ?: activeUserName
                    openedAt = c.getString(3)?.trim() ?: ""
                    notifiedAt = c.getString(4)?.trim() ?: ""
                }
            }
            if (shiftId <= 0 || notifiedAt.isNotEmpty()) return
            val dedupKey = "fired_shift_$shiftId"
            if (prefs.getBoolean(dedupKey, false)) return

            var defCode = "YER"
            val curRates = HashMap<String, Double>()
            try {
                db.rawQuery("SELECT value FROM settings WHERE key = 'defaultCurrency' LIMIT 1", null).use { c ->
                    if (c.moveToFirst()) {
                        val v = c.getString(0)?.trim()?.uppercase(Locale.US) ?: ""
                        if (v.isNotEmpty()) defCode = v
                    }
                }
                db.rawQuery("SELECT code, rate FROM currencies", null).use { c ->
                    while (c.moveToNext()) {
                        val code = c.getString(0)?.trim()?.uppercase(Locale.US) ?: ""
                        val rate = c.getDouble(1)
                        if (code.isNotEmpty() && rate > 0.0) curRates[code] = rate
                    }
                }
            } catch (_: Exception) {}

            var sales = 0.0
            var returns = 0.0
            var invoices = 0
            val shiftQueryArgs = if (shiftUserId > 0) {
                arrayOf(shiftId.toString(), shiftUserId.toString())
            } else {
                arrayOf(shiftId.toString())
            }
            val shiftFilterSql = if (shiftUserId > 0) {
                "(shift_id = ? OR (shift_id IS NULL AND created_by_user_id = ?))"
            } else {
                "shift_id = ?"
            }
            db.rawQuery(
                """
                SELECT type, amount, account_kind, description, notes, category, doc_kind,
                       shift_id, created_by_user_id, date, currency, rate
                FROM transactions
                WHERE COALESCE(deleted_at,'') = '' AND status != 'cancelled' AND $shiftFilterSql
                """.trimIndent(),
                shiftQueryArgs,
            ).use { c ->
                while (c.moveToNext()) {
                    val docKind = c.getString(6)?.trim() ?: ""
                    if (docKind == "purchase" || docKind == "purchase_payment") continue
                    val desc = c.getString(3)?.trim() ?: ""
                    if (desc.startsWith("دفعة مقدمة من فاتورة")) continue
                    val txShiftId = if (c.isNull(7)) -1 else c.getInt(7)
                    val txCreator = if (c.isNull(8)) -1 else c.getInt(8)
                    val txDate = c.getString(9)?.trim() ?: ""

                    val belongs = if (txShiftId > 0) {
                        txShiftId == shiftId
                    } else {
                        shiftUserId > 0 && txCreator == shiftUserId && txDate >= openedAt
                    }
                    if (!belongs) continue

                    val type = c.getString(0)?.trim() ?: ""
                    val rawAmount = c.getDouble(1)
                    val accKind = c.getString(2)?.trim() ?: "customer"
                    val notes = c.getString(4) ?: ""
                    val cat = c.getString(5)?.trim() ?: ""
                    val txCur = c.getString(10)?.trim()?.uppercase(Locale.US) ?: defCode
                    val txRate = if (c.isNull(11)) 1.0 else c.getDouble(11)

                    val isRet = desc.startsWith("مرتجع ") ||
                        cat == "مرتجع مبيعات" ||
                        notes.contains("[ORIG_TX:")
                    val isSale = !isRet &&
                        (type == "revenue" || (type == "debit" && accKind != "supplier"))
                    if (!isSale && !isRet) continue

                    val amount = convertAmountToDefault(rawAmount, txCur, txRate, defCode, curRates)
                    if (isSale) {
                        sales += amount
                        invoices++
                    } else if (isRet) {
                        returns += amount
                    }
                }
            }

            val net = (sales - returns).coerceAtLeast(0.0)
            if (invoices <= 0 && sales <= 0.0 && returns <= 0.0) return

            val who = if (shiftUserName.isNotEmpty()) shiftUserName else "الموظف"
            val amountStr = "${formatMoney(net, decimals)} $symbol"
            val title = "موعد انتهاء دوام $who"
            val body = "بلغت مبيعات وردية $who حتى الآن $amountStr عبر $invoices عملية."

            val shown = NotificationHelper.showNotification(
                context = context,
                title = title,
                body = body,
                sound = sound,
                entityType = "work_shift",
                entityId = "$shiftId",
                explicitNotifId = 9102,
            )
            if (shown) {
                prefs.edit().putBoolean(dedupKey, true).apply()
            }
        } catch (_: Exception) {
        } finally {
            try {
                db?.close()
            } catch (_: Exception) {}
        }
    }

    private fun convertAmountToDefault(
        amount: Double,
        txCurrency: String,
        txRate: Double,
        defCode: String,
        curRates: Map<String, Double>,
    ): Double {
        if (txCurrency.isEmpty() || txCurrency == defCode) return amount
        val rawRate = if (txRate.isFinite() && txRate > 0.0 && txRate != 1.0) {
            txRate
        } else {
            curRates[txCurrency] ?: 1.0
        }
        val effRate = if (rawRate.isFinite() && rawRate > 0.0) rawRate else 1.0
        val defRate = curRates[defCode] ?: 1.0
        return if (defRate.isFinite() && defRate > 0.0 && defRate != 1.0) {
            (amount * effRate) / defRate
        } else {
            amount * effRate
        }
    }

    private fun parseToLocalDateKey(raw: String, outFmt: SimpleDateFormat): String? {
        val s = raw.trim()
        if (s.isEmpty()) return null
        val patterns = arrayOf(
            "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
            "yyyy-MM-dd'T'HH:mm:ss'Z'",
            "yyyy-MM-dd'T'HH:mm:ss.SSSX",
            "yyyy-MM-dd'T'HH:mm:ssX",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd",
        )
        for (p in patterns) {
            try {
                val fmt = SimpleDateFormat(p, Locale.US).apply {
                    if (p.endsWith("'Z'")) {
                        timeZone = java.util.TimeZone.getTimeZone("UTC")
                    }
                }
                val dt: Date? = fmt.parse(s)
                if (dt != null) {
                    return outFmt.format(dt)
                }
            } catch (_: Exception) {}
        }
        return if (s.length >= 10 && Regex("""^\d{4}-\d{2}-\d{2}""").containsMatchIn(s)) {
            s.substring(0, 10)
        } else {
            null
        }
    }

    private fun formatMoney(amount: Double, decimals: Int): String {
        val dec = decimals.coerceIn(0, 3)
        val pattern = if (dec == 0) "#,##0" else "#,##0." + "0".repeat(dec)
        val sym = DecimalFormatSymbols(Locale.US)
        return DecimalFormat(pattern, sym).format(amount)
    }
}
