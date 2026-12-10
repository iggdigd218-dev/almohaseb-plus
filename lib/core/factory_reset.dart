// (دفعة 52) إعادة ضبط المصنع لنسخة سطح المكتب:
// حذف ملف قاعدة البيانات نفسه من القرص (nexora.db + wal/shm) بعد إغلاق
// الاتصال — الحل الجذري للبيانات القديمة العالقة التي لا يمكن تنظيفها
// يدوياً على ويندوز، ثم إقلاع نظيف من شاشة الترحيب.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'database.dart';
import 'db_init.dart';
import 'media_paths.dart';

class FactoryReset {
  FactoryReset._();

  /// اسم ملف النسخة الصامتة قبل الانضمام إلى مؤسسة.
  static const String kBackupBeforeJoining = 'backup_before_joining.nexora';

  /// اسم ملف النسخة الصامتة قبل تبديل الحساب إلى مؤسسة أخرى.
  static const String kBackupBeforeSwitch = 'pre_switch_backup.nexora';

  /// (دفعة 65) الجداول المحاسبية وحدها — كل ما يمثل «حسابات الموظف
  /// الشخصية» قبل الانضمام. الترتيب حاسم: الأبناء قبل الآباء احتراماً
  /// لقيود المفتاح الأجنبي.
  /// لا تُمسّ: settings، sync_meta، devices، google_auth، workspaces،
  /// users، currencies — هوية الجهاز وإعداداته تبقى سليمة.
  static const List<String> kAccountingTables = <String>[
    'transaction_items', // ابن transactions/items
    'stock_moves',       // ابن items
    'messages',          // ابن conversations
    'transactions',
    'vouchers',
    'work_shifts',
    'items',
    'item_categories',
    'categories',
    'sections',
    'conversations',
    'trash',
    'activity',
    'notifications',
    'templates',
    'operations',
    'sync_queue',
    'accounts',
    'currencies',
  ];

  /// (دفعة 65) تفريغ الجداول المحاسبية مع **الإبقاء** على هوية الجهاز
  /// وإعداداته. يُستخدم عند الانضمام لمؤسسة أو تبديل الحساب، لمنع تداخل
  /// حركات الموظف السابقة مع حسابات المتجر.
  /// تُعيد عدد الجداول التي فُرّغت فعلاً.
  static Future<int> wipeAccountingTables(
    Database db, {
    bool preserveOperations = false,
  }) async {
    var wiped = 0;
    for (final table in kAccountingTables) {
      if (preserveOperations && table == 'operations') {
        await AppDatabase.ensureOperationsPreSnapshotColumn(db);
        try {
          await db.update(
            'operations',
            {'synced': 1, 'is_synced': 1, 'is_pre_snapshot': 1},
            where:
                'synced = 0 OR is_synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
          );
        } catch (_) {
          try {
            await db.update(
              'operations',
              {'synced': 1, 'is_pre_snapshot': 1},
              where: 'synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
            );
          } catch (_) {
            try {
              await db.update('operations', {'synced': 1}, where: 'synced = 0');
            } catch (_) {}
          }
        }
        continue;
      }
      try {
        await db.delete(table);
        wiped++;
      } catch (e) {
        // جدول غير موجود في هذا المخطط — يُتجاوز بلا أثر.
        debugPrint('FactoryReset: wipe $table: $e');
      }
    }
    return wiped;
  }

  /// (دفعة 65) نسخة احتياطية **صامتة** قبل عملية مُدمّرة (الانضمام أو
  /// التبديل). تُكتب في مجلد النسخ داخل مستندات التطبيق — وهو المجلد
  /// نفسه الذي يحفظ فيه المستخدم نسخه، فتظهر له في قائمة الاستعادة.
  /// تُعيد null عند الفشل: الفشل هنا **أفضل جهد** ولا يمنع العملية،
  /// لأن حبس المستخدم عن الانضمام أسوأ من احتمال غياب النسخة.
  static Future<File?> silentBackup(
    Map<String, dynamic> data, {
    required String fileName,
  }) async {
    try {
      final docs = await MediaPaths.ensureDocsDir();
      if (docs == null) return null;
      final dir = Directory(p.join(docs, 'backups'));
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File(p.join(dir.path, fileName));
      final json = const JsonEncoder.withIndent('  ').convert(data);
      await file.writeAsString(json, flush: true);
      return file;
    } catch (e) {
      debugPrint('FactoryReset: silentBackup: $e');
      return null;
    }
  }

  /// ينفّذ التصفير الكامل. يعيد قائمة بما حُذف (للتشخيص).
  /// الترتيب حاسم:
  ///  1) إغلاق اتصال SQLite وإعادة ضبط مؤشر المنشأة النشطة.
  ///  2) حذف nexora.db وكافة قواعد بيانات المنشآت المعزولة (nexora_*.db) وملفاتها المؤقتة (-wal/-shm/-journal).
  ///  3) حذف وسائط الدردشة والمرفقات ومجلدات المؤشرات من مجلد المستندات.
  /// بعدها يجب على المستدعي إعادة تشغيل حالة التطبيق (شاشة الترحيب).
  static Future<List<String>> wipeAllLocalData() async {
    final deleted = <String>[];
    // 1) أغلق القاعدة وأعد ضبط مؤشر المنشأة أولاً — ويندوز يقفل الملفات المفتوحة.
    try {
      await AppDatabase.instance.closeAndResetWorkspace();
    } catch (e) {
      debugPrint('FactoryReset: closeAndResetWorkspace: $e');
      try {
        await AppDatabase.instance.close();
      } catch (_) {}
    }
    // 2) احذف ملفات القاعدة الافتراضية وكافة قواعد المنشآت المعزولة (nexora*.db*).
    try {
      final dirPath = await databaseDirectory();
      for (final name in const [
        'nexora.db',
        'nexora.db-wal',
        'nexora.db-shm',
        'nexora.db-journal',
      ]) {
        final f = File(p.join(dirPath, name));
        if (await f.exists()) {
          await f.delete();
          deleted.add(name);
        }
      }
      final dbDir = Directory(dirPath);
      if (await dbDir.exists()) {
        await for (final entity in dbDir.list(followLinks: false)) {
          if (entity is File) {
            final base = p.basename(entity.path);
            final isNexoraDbFile = base.startsWith('nexora') &&
                (base.endsWith('.db') ||
                    base.endsWith('.db-wal') ||
                    base.endsWith('.db-shm') ||
                    base.endsWith('.db-journal') ||
                    base.endsWith('.db.tmp'));
            if (isNexoraDbFile && !deleted.contains(base)) {
              await entity.delete();
              deleted.add(base);
            }
          } else if (entity is Directory) {
            final base = p.basename(entity.path);
            if (base.startsWith('nexora')) {
              await entity.delete(recursive: true);
              deleted.add('$base/');
            }
          }
        }
      }
    } catch (e) {
      debugPrint('FactoryReset: delete db files: $e');
      rethrow; // فشل حذف القاعدة = فشل التصفير — لا نتظاهر بالنجاح.
    }
    // 3) وسائط الدردشة/المرفقات ومجلدات المؤشرات (أفضل جهد — غيابها لا يفشل التصفير).
    try {
      final docs = await MediaPaths.ensureDocsDir();
      if (docs != null) {
        for (final sub in const [
          'chat_media',
          'attachments',
          'backups',
          'receipts',
          'thumbs',
          'indicators',
        ]) {
          final d = Directory(p.join(docs, sub));
          if (await d.exists()) {
            await d.delete(recursive: true);
            deleted.add('$sub/');
          }
        }
      }
    } catch (e) {
      debugPrint('FactoryReset: media wipe: $e');
    }
    return deleted;
  }
}
