#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""محرك التدقيق الشامل والفاحص الذري للمنظومة — almohaseb-plus.

خصائص الأمان والتشغيل:
- تشخيصي وقراءة فقط بنسبة 100% (Read-Only): لا يعدّل أي ملف كود ولا أي قاعدة بيانات.
- عند تمرير قاعدة بيانات عبر --db، تُفتح بوضع القراءة فقط الإلزامي (SQLite URI ?mode=ro).
- معالجة أخطاء شاملة (Zero-Crash): أي خطأ غير متوقع داخل فحص معين يُوثّق كملاحظة
  ولا يوقف بقية الفحوصات مطلقاً.
- يعمل بالاعتماد على المكتبة القياسية لبايثون 3 فقط دون أي حزم خارجية.
"""

from __future__ import annotations

import argparse
import collections
import datetime
import json
import os
import pathlib
import re
import sqlite3
import sys
import traceback
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Optional, Set, Tuple


# ──────────────────────────────────────────────────────────────────────────────
# نماذج البيانات الأساسية للتقرير
# ──────────────────────────────────────────────────────────────────────────────

SEVERITY_PASS = "سليم"
SEVERITY_INFO = "معلومة"
SEVERITY_WARN = "تحذير"
SEVERITY_CRIT = "حرج"


@dataclass
class Finding:
    severity: str
    title: str
    detail: str
    location: str = ""
    recommendation: str = ""

    def to_dict(self) -> Dict[str, str]:
        return {
            "severity": self.severity,
            "title": self.title,
            "detail": self.detail,
            "location": self.location,
            "recommendation": self.recommendation,
        }


@dataclass
class DomainResult:
    index: int
    name: str
    passed: int = 0
    findings: List[Finding] = field(default_factory=list)
    errors: List[str] = field(default_factory=list)

    def add_pass(self) -> None:
        self.passed += 1

    def add(
        self,
        severity: str,
        title: str,
        detail: str,
        location: str = "",
        recommendation: str = "",
    ) -> None:
        self.findings.append(
            Finding(
                severity=severity,
                title=title,
                detail=detail,
                location=location,
                recommendation=recommendation,
            )
        )

    @property
    def crit_count(self) -> int:
        return sum(1 for f in self.findings if f.severity == SEVERITY_CRIT)

    @property
    def warn_count(self) -> int:
        return sum(1 for f in self.findings if f.severity == SEVERITY_WARN)

    @property
    def info_count(self) -> int:
        return sum(1 for f in self.findings if f.severity == SEVERITY_INFO)

    def to_dict(self) -> Dict[str, object]:
        return {
            "index": self.index,
            "name": self.name,
            "passed": self.passed,
            "crit_count": self.crit_count,
            "warn_count": self.warn_count,
            "info_count": self.info_count,
            "findings": [f.to_dict() for f in self.findings],
            "errors": list(self.errors),
        }


# ──────────────────────────────────────────────────────────────────────────────
# أدوات قراءة الملفات (Read-Only)
# ──────────────────────────────────────────────────────────────────────────────


class RepoSnapshot:
    """لقطة قراءة فقط لمحتوى المستودع في الذاكرة لتسريع الفحص الذري."""

    def __init__(self, root: pathlib.Path) -> None:
        self.root = root.resolve()
        self.dart_files: Dict[str, str] = {}
        self.dart_lines: Dict[str, List[str]] = {}
        self.load_errors: List[str] = []
        self._load()

    def _load(self) -> None:
        lib_dir = self.root / "lib"
        if not lib_dir.exists():
            self.load_errors.append(f"المجلد lib/ غير موجود تحت {self.root}")
            return
        for p in sorted(lib_dir.rglob("*.dart")):
            try:
                rel = p.relative_to(self.root).as_posix()
                txt = p.read_text(encoding="utf-8", errors="replace")
                self.dart_files[rel] = txt
                self.dart_lines[rel] = txt.splitlines()
            except Exception as exc:
                self.load_errors.append(f"تعذّرت قراءة {p}: {exc}")

    def read(self, rel_path: str) -> str:
        return self.dart_files.get(rel_path, "")

    def line_of(self, rel_path: str, offset: int) -> int:
        txt = self.dart_files.get(rel_path, "")
        return txt.count("\n", 0, max(0, offset)) + 1

    def iter_prefix(self, prefix: str) -> List[Tuple[str, str]]:
        return [
            (k, v)
            for k, v in self.dart_files.items()
            if k.startswith(prefix)
        ]

    def all_combined(self) -> str:
        return "\n".join(self.dart_files.values())


def safe_run_domain(
    domain: DomainResult,
    fn: Callable[[DomainResult], None],
) -> None:
    """تنفيذ كل محور معزولاً بأمان مطلق يمنع انهيار الفاحص."""
    try:
        fn(domain)
    except Exception as exc:
        tb = traceback.format_exc(limit=3).strip().replace("\n", " | ")
        domain.errors.append(f"{exc} ({tb})")
        domain.add(
            SEVERITY_WARN,
            "تعذّر إكمال جزء من الفحص الداخلي",
            f"تم احتواء الخطأ بأمان ومواصلة بقية الفحوصات: {exc}",
        )


def open_sqlite_readonly(db_path: pathlib.Path) -> sqlite3.Connection:
    """فتح SQLite بوضع القراءة فقط الإلزامي دون أي قابلية للكتابة."""
    resolved = db_path.resolve()
    if not resolved.exists():
        raise FileNotFoundError(f"ملف قاعدة البيانات غير موجود: {resolved}")
    uri = f"file:{resolved.as_posix()}?mode=ro"
    return sqlite3.connect(uri, uri=True, timeout=5.0)


def extract_db_tables(snap: RepoSnapshot) -> Dict[str, int]:
    """استخراج جميع الجداول المعرّفة في lib/core/database.dart مع رقم السطر."""
    db_src = snap.read("lib/core/database.dart")
    tables: Dict[str, int] = {}
    for m in re.finditer(r"CREATE TABLE IF NOT EXISTS\s+([a-zA-Z_][a-zA-Z0-9_]*)", db_src):
        tbl = m.group(1)
        if tbl not in tables:
            tables[tbl] = snap.line_of("lib/core/database.dart", m.start())
    return tables


# ──────────────────────────────────────────────────────────────────────────────
# المحور 1: فحص آلية المزامنة والعمليات غير المتزامنة
# ──────────────────────────────────────────────────────────────────────────────


NON_SYNCED_INTERNAL_TABLES: Set[str] = {
    "activity",
    "conversations",
    "currencies_v21",
    "devices",
    "devices_v22",
    "google_auth",
    "item_valuations",
    "messages",
    "notifications",
    "operations",
    "settings",
    "sync_meta",
    "sync_quarantine",
    "sync_queue",
    "templates",
    "transaction_items",
    "trash",
    "warehouse_transfer_items",
    "workspaces",
}

CHILD_OR_EMBEDDED_SYNC_TABLES: Set[str] = {
    "transaction_items",
    "warehouse_transfer_items",
}


def audit_sync_mechanism(snap: RepoSnapshot, d: DomainResult, db_path: Optional[pathlib.Path]) -> None:
    tables = extract_db_tables(snap)
    repo_src = snap.read("lib/data/repository.dart")
    op_src = snap.read("lib/data/sync/operation.dart")
    apply_src = snap.read("lib/data/sync/apply_remote.dart")
    sync_engine_src = snap.read("lib/data/sync/sync_engine.dart")

    if not tables:
        d.add(
            SEVERITY_WARN,
            "تعذّر استخراج جداول قاعدة البيانات",
            "لم يُعثر على تعريفات CREATE TABLE IF NOT EXISTS في lib/core/database.dart",
            location="lib/core/database.dart",
        )
    else:
        d.add_pass()

    # استخراج جميع قيم EntityKind
    ek_match = re.search(r"enum\s+EntityKind\s*\{([^}]+)\}", op_src, re.S)
    entity_kinds: Set[str] = set()
    if ek_match:
        for raw_line in ek_match.group(1).splitlines():
            clean = raw_line.split("//")[0].strip().rstrip(",;")
            if re.match(r"^[a-zA-Z_][a-zA-Z0-9_]*$", clean):
                entity_kinds.add(clean)

    # مطابقة كل جدول أعمال مع مسجل المزامنة أو apply_remote
    for tbl, line_no in sorted(tables.items()):
        if tbl in NON_SYNCED_INTERNAL_TABLES:
            continue
        mentioned_in_repo = (f"'{tbl}'" in repo_src) or (f'"{tbl}"' in repo_src)
        mentioned_in_apply = (f"'{tbl}'" in apply_src) or (f'"{tbl}"' in apply_src)
        has_queue_or_rec = (
            f"table == '{tbl}'" in repo_src
            or f"'{tbl}' => EntityKind." in repo_src
            or f"('{tbl}', EntityKind." in repo_src
        )
        if mentioned_in_apply and (has_queue_or_rec or tbl in CHILD_OR_EMBEDDED_SYNC_TABLES):
            d.add_pass()
        elif not mentioned_in_apply:
            d.add(
                SEVERITY_WARN,
                f"جدول أعمال غير ظاهر في apply_remote: {tbl}",
                f"الجدول `{tbl}` معرّف في المخطط لكنه لا يظهر في تطبيق العمليات البعيدة (apply_remote.dart).",
                location=f"lib/core/database.dart:{line_no}",
                recommendation=f"تأكد من إضافة `{tbl}` إلى مسجل المزامنة ومطبّق العمليات أو تصنيفه كجدول محلي داخلي.",
            )
        elif not has_queue_or_rec and mentioned_in_repo:
            d.add(
                SEVERITY_INFO,
                f"تحقق من تسجيل عمليات المزامنة للجدول: {tbl}",
                f"الجدول `{tbl}` يظهر في المستودع وapply_remote لكن لم يُرصد ربط صريح بالنمط القياسي لـ EntityKind.",
                location=f"lib/core/database.dart:{line_no}",
                recommendation=f"راجع جميع دوال insert/update/delete على `{tbl}` للتأكد من استدعاء SyncRecorder أو queueOperation.",
            )

    # فحص كتل catch (_) {} الصامتة في repository / sync / backup
    empty_catch_pat = re.compile(r"catch\s*\(\s*_\s*\)\s*\{\s*\}", re.M)
    critical_targets = [
        rel for rel in sorted(snap.dart_files.keys())
        if rel.startswith("lib/data/repository")
        or rel.startswith("lib/data/backup")
        or rel.startswith("lib/data/sync/")
    ]
    silent_hits = 0
    for rel in critical_targets:
        txt = snap.read(rel)
        for m in empty_catch_pat.finditer(txt):
            silent_hits += 1
            if silent_hits <= 25:
                d.add(
                    SEVERITY_WARN,
                    "كتلة خطأ صامتة catch (_) {} في مسار حرج",
                    "ابتلاع الأخطاء دون تسجيل تشخيصي يصعّب تتبّع أعطال المزامنة والنسخ.",
                    location=f"{rel}:{snap.line_of(rel, m.start())}",
                    recommendation="استبدلها بـ DiagnosticLogger.instance.recordError مع الاحتفاظ بسلوك التعافي الآمن.",
                )
    if silent_hits == 0:
        d.add_pass()
    elif silent_hits > 25:
        d.add(
            SEVERITY_WARN,
            "إجمالي كتل الصمت المتبقية أعلى من الحد المعروض",
            f"تم رصد {silent_hits} كتلة catch (_) {{}} إجمالاً (عُرض أول 25 موضعاً فقط).",
            recommendation="أكمل تنظيف كافة الكتل المتبقية في lib/data/sync/ وlib/data/repository*.",
        )

    # التحقق من وجود حارس الحجر الصحي ومعالجة الطابور
    if "SyncQuarantineStore" in apply_src or "SyncQuarantineStore" in sync_engine_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "غياب تكامل SyncQuarantineStore",
            "لم يُرصد استدعاء مباشر لمتجر الحجر الصحي داخل apply_remote أو sync_engine.",
            location="lib/data/sync/",
        )

    if db_path is not None:
        conn = open_sqlite_readonly(db_path)
        try:
            cur = conn.cursor()
            cur.execute("SELECT name FROM sqlite_master WHERE type='table'")
            existing = {r[0] for r in cur.fetchall()}
            if "sync_queue" in existing:
                cur.execute("SELECT status, COUNT(*) FROM sync_queue GROUP BY status")
                counts = dict(cur.fetchall())
                failed = int(counts.get("failed", 0) or 0)
                pending = int(counts.get("pending", 0) or 0)
                if failed > 0:
                    d.add(
                        SEVERITY_CRIT,
                        "عمليات فاشلة عالقة في طابور المزامنة",
                        f"يوجد {failed} عملية بحالة failed و{pending} عملية بحالة pending في sync_queue.",
                        location=f"{db_path.name}:sync_queue",
                        recommendation="افتح شاشة مراجعة العمليات المعلّقة وحلّل سبب رفض كل عملية.",
                    )
                elif pending > 50:
                    d.add(
                        SEVERITY_WARN,
                        "تراكم عمليات غير متزامنة في sync_queue",
                        f"يوجد {pending} عملية pending بانتظار الرفع السحابي.",
                        location=f"{db_path.name}:sync_queue",
                    )
                else:
                    d.add_pass()
            if "sync_quarantine" in existing:
                cur.execute("SELECT status, COUNT(*) FROM sync_quarantine GROUP BY status")
                q_counts = dict(cur.fetchall())
                q_pending = int(q_counts.get("pending", 0) or 0)
                q_manual = int(q_counts.get("failed_manual", 0) or 0)
                if q_pending + q_manual > 0:
                    d.add(
                        SEVERITY_WARN,
                        "سجلات عالقة في الحجر الصحي",
                        f"يوجد {q_pending} سجل pending و{q_manual} سجل failed_manual في sync_quarantine.",
                        location=f"{db_path.name}:sync_quarantine",
                        recommendation="راجع السجلات في نافذة الحجر الصحي وعالج السبب الجذري قبل إغلاقها.",
                    )
                else:
                    d.add_pass()
        finally:
            conn.close()


# ──────────────────────────────────────────────────────────────────────────────
# المحور 2: فحص استرجاع اللقطات السحابية للأجهزة وبيانات العميل
# ──────────────────────────────────────────────────────────────────────────────


REQUIRED_SNAPSHOT_DOMAINS: List[str] = [
    "items",
    "accounts",
    "transactions",
    "transaction_items",
    "vouchers",
    "warehouses",
    "warehouse_stocks",
    "stock_moves",
    "cashboxes",
    "cashbox_moves",
    "currencies",
    "users",
    "devices",
    "employees",
    "employee_ledger",
    "work_shifts",
    "settings",
]


def audit_snapshot_recovery(snap: RepoSnapshot, d: DomainResult) -> None:
    sa_path = "lib/data/sync/snapshot_apply.dart"
    cj_path = "lib/data/sync/cloud_join.dart"
    sa_src = snap.read(sa_path)
    cj_src = snap.read(cj_path)

    m = re.search(
        r"kCoreSnapshotTables\s*=\s*(?:const\s*)?\[([^\]]+)\]",
        sa_src,
        re.S,
    )
    snapshot_tables: Set[str] = set()
    if m:
        snapshot_tables = set(re.findall(r"['\"]([a-zA-Z0-9_]+)['\"]", m.group(1)))
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "تعذّر العثور على kCoreSnapshotTables",
            "لم يُرصد تعريف قائمة جداول اللقطة الأساسية في snapshot_apply.dart.",
            location=sa_path,
        )

    for tbl in REQUIRED_SNAPSHOT_DOMAINS:
        if tbl in snapshot_tables or (tbl == "settings" and ("'settings'" in sa_src or '"settings"' in sa_src)):
            d.add_pass()
        else:
            d.add(
                SEVERITY_CRIT,
                f"جدول أساسي مفقود من استرجاع اللقطة السحابية: {tbl}",
                f"الجدول `{tbl}` غير موجود ضمن kCoreSnapshotTables في snapshot_apply.dart وقد تُفقد بياناته عند الانضمام أو الاستعادة.",
                location=sa_path,
                recommendation=f"أضف `{tbl}` إلى kCoreSnapshotTables وتحقق من تضمينه في تصدير واستيراد اللقطة في cloud_join.dart.",
            )

    # مطابقة cloud_join.dart مع snapshot_apply.dart
    missing_in_cloud_join = sorted(t for t in snapshot_tables if f"'{t}'" not in cj_src and f'"{t}"' not in cj_src)
    if missing_in_cloud_join:
        d.add(
            SEVERITY_WARN,
            "جداول في اللقطة غير مذكورة في cloud_join.dart",
            "الجداول التالية موجودة في kCoreSnapshotTables لكنها غير ظاهرة في cloud_join.dart: "
            + ", ".join(missing_in_cloud_join),
            location=cj_path,
            recommendation="وحّد قائمة تصدير اللقطة في cloud_join.dart مع SnapshotApply.kCoreSnapshotTables.",
        )
    else:
        d.add_pass()

    # منع توريث بريد المالك أو صلاحياته لجهاز العضو
    owner_guard_ok = (
        ("owner_email" in sa_src or "owner_email" in cj_src)
        and ("is_owner" in sa_src or "is_owner" in cj_src)
        and ("workspaceMode" in sa_src or "workspaceMode" in cj_src)
    )
    if owner_guard_ok:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "نقص ضوابط عزل هوية المالك عن جهاز العضو",
            "لم يُتحقق من وجود فحوصات owner_email وis_owner وworkspaceMode مجتمعة أثناء استعادة اللقطة/الانضمام.",
            location=f"{sa_path} / {cj_path}",
            recommendation="تأكد من تصفير is_owner وحجب بريد المالك وصلاحياته السيادية عند انضمام عضو جديد.",
        )

    # فحص الحفاظ على workspace_id وتطبيعه عند الاستعادة
    if "workspace_id" in sa_src and "COALESCE" in sa_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "تحقق من تطبيع workspace_id أثناء استعادة اللقطة",
            "لم يُرصد تطبيع صريح لـ workspace_id الفارغ أو التراثي داخل snapshot_apply.dart.",
            location=sa_path,
        )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 3: فحص الصلاحيات والأدوار وحماية البيانات المالية
# ──────────────────────────────────────────────────────────────────────────────


SENSITIVE_REPO_METHODS: List[str] = [
    "deleteUser",
    "promoteToDeputy",
    "revokeDevice",
    "restoreDevice",
    "expelDevice",
    "transferOwnership",
    "reconcileInventory",
    "baselineCurrentInventoryAsTruth",
]

SENSITIVE_UI_SCREENS: List[str] = [
    "lib/ui/devices_screen.dart",
    "lib/ui/group_management_screen.dart",
    "lib/ui/cashboxes_screen.dart",
    "lib/ui/data_health_screen.dart",
    "lib/ui/backup_screen.dart",
    "lib/ui/reports_screen.dart",
    "lib/ui/employees_screen.dart",
]


def _extract_method_body(src: str, method_name: str, window: int = 3500) -> Tuple[int, str]:
    m = re.search(rf"Future<[^>]*>\s+{re.escape(method_name)}\s*\(", src)
    if not m:
        return -1, ""
    line = src.count("\n", 0, m.start()) + 1
    return line, src[m.start() : m.start() + window]


def audit_permissions_and_roles(snap: RepoSnapshot, d: DomainResult) -> None:
    repo_src = snap.read("lib/data/repository.dart")
    guard_tokens = (
        "_ensureOwnerDeviceForManagement",
        "isWorkspaceOwner",
        "_ensureCan",
        "canManageGroup",
        "ownerOnly",
    )

    for method in SENSITIVE_REPO_METHODS:
        line_no, body = _extract_method_body(repo_src, method, window=1800)
        if line_no < 0:
            d.add(
                SEVERITY_INFO,
                f"دالة إدارية غير مطابقة للاسم المتوقع: {method}",
                f"لم يُعثر على تعريف `{method}` في repository.dart — قد يكون اسمها تغيّر أو نُقلت.",
                location="lib/data/repository.dart",
            )
            continue
        if any(tok in body for tok in guard_tokens):
            d.add_pass()
        else:
            d.add(
                SEVERITY_CRIT,
                f"دالة حساسة بدون حارس صلاحية/ملكية ظاهر: {method}",
                f"لم يُرصد استدعاء _ensureOwnerDeviceForManagement أو isWorkspaceOwner أو _ensureCan في بداية `{method}`.",
                location=f"lib/data/repository.dart:{line_no}",
                recommendation=f"أضف فحص الملكية/الصلاحية الصريح في أول سطور `{method}` لمنع استدعائها من حساب عضو غير مخوّل.",
            )

    # فحص بث EntityKind.user غير المحمي داخل repository.dart
    for m in re.finditer(r"entityType\s*:\s*EntityKind\.user\b", repo_src):
        ln = snap.line_of("lib/data/repository.dart", m.start())
        ctx = repo_src[max(0, m.start() - 1200) : m.start()]
        if any(tok in ctx for tok in ("isWorkspaceOwner", "isOwnerNow", "isOwnerDevice", "_ensureOwnerDeviceForManagement")):
            d.add_pass()
        else:
            d.add(
                SEVERITY_CRIT,
                "بث EntityKind.user دون حارس ملكية قريب",
                "رُصد بث عملية EntityKind.user بدون التحقق من ملكية المنشأة في السياق المجاور مباشرة.",
                location=f"lib/data/repository.dart:{ln}",
                recommendation="تأكد من حماية هذا المسار بشرط isWorkspaceOwner() حتى لا تدخل عمليات الأعضاء الحجر الصحي.",
            )

    # فحص الشاشات الحساسة في الواجهة
    ui_guard_tokens = (
        "isOwnerProvider",
        "isWorkspaceOwner",
        "canManageGroup",
        "deviceRoleProvider",
        "currentUserProvider",
        "isAdmin",
        "isOwner",
        ".can(",
        "isVisitMode",
    )
    for rel in SENSITIVE_UI_SCREENS:
        src = snap.read(rel)
        if not src:
            continue
        if any(tok in src for tok in ui_guard_tokens):
            d.add_pass()
        else:
            d.add(
                SEVERITY_WARN,
                f"شاشة حساسة قد تفتقر لحارس دور مرئي: {pathlib.Path(rel).name}",
                "لم تُرصد مؤشرات تحقق من الدور/الملكية (isOwner / isAdmin / .can) داخل ملف الشاشة.",
                location=rel,
                recommendation="تأكد من إخفاء أو تعطيل أزرار الحذف/التعديل/الأرباح/الصندوق الرئيسي للمستخدم غير المخوّل.",
            )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 4: كشف الأكواد الميتة والمهملة (Dead & Unused Code)
# ──────────────────────────────────────────────────────────────────────────────


def audit_dead_code(snap: RepoSnapshot, d: DomainResult) -> None:
    all_texts: Dict[str, str] = dict(snap.dart_files)
    # نضم أيضاً ملفات main.dart والمشاريع الفرعية إن وُجدت خارج lib (لا داعي لـ test/)
    dead_files: List[Tuple[str, str]] = []

    for rel in sorted(all_texts.keys()):
        if rel in ("lib/main.dart", "lib/firebase_options.dart"):
            continue
        if rel.endswith(".g.dart") or rel.endswith(".freezed.dart"):
            continue
        base = pathlib.Path(rel).name
        # البحث عن أي استيراد أو export يشير لهذا الملف
        used = False
        for other_rel, other_txt in all_texts.items():
            if other_rel == rel:
                continue
            if base in other_txt:
                used = True
                break
        if not used:
            dead_files.append((rel, base))

    if not dead_files:
        d.add_pass()
    else:
        for rel, base in dead_files[:20]:
            d.add(
                SEVERITY_INFO,
                f"ملف غير مستورد داخل lib/: {base}",
                f"الملف `{rel}` لا يظهر كاستيراد أو export في أي ملف آخر داخل lib/ (قد يكون أداة مستقلة أو كوداً مهجورًا).",
                location=rel,
                recommendation="تحقق مما إذا كان يُستخدم عبر مسار اختبار أو بناء منفصل، وإلا يمكن جدولته للأرشفة أو الحذف الآمن.",
            )
        if len(dead_files) > 20:
            d.add(
                SEVERITY_INFO,
                "عدد إضافي من الملفات غير المستوردة",
                f"إجمالي الملفات غير المستوردة داخل lib/: {len(dead_files)} (عُرض أول 20).",
            )

    # فحص الفئات (Classes) العامة المعرّفة في lib/ui/ وغير المشار إليها في أي ملف آخر
    ui_class_pat = re.compile(r"^class\s+([A-Z][a-zA-Z0-9_]*)\s+(?:extends|implements|with|\{)", re.M)
    unused_classes: List[Tuple[str, int, str]] = []
    for rel, txt in snap.iter_prefix("lib/ui/"):
        for m in ui_class_pat.finditer(txt):
            cls_name = m.group(1)
            if cls_name.startswith("_") or cls_name.endswith("State"):
                continue
            ln = snap.line_of(rel, m.start())
            # عدد الظهور في بقية الملفات أو أكثر من مرتين في نفس الملف
            external_refs = sum(
                1 for other_rel, other_txt in all_texts.items()
                if other_rel != rel and re.search(rf"\b{re.escape(cls_name)}\b", other_txt)
            )
            local_refs = len(re.findall(rf"\b{re.escape(cls_name)}\b", txt))
            if external_refs == 0 and local_refs <= 2:
                unused_classes.append((rel, ln, cls_name))

    if not unused_classes:
        d.add_pass()
    else:
        for rel, ln, cls_name in unused_classes[:20]:
            d.add(
                SEVERITY_INFO,
                f"فئة واجهة غير مستدعاة: {cls_name}",
                f"الفئة `{cls_name}` لا يظهر لها استدعاء خارجي في بقية ملفات lib/.",
                location=f"{rel}:{ln}",
                recommendation="راجع هل الفئة شاشة مهجورة أم مكون قيد الإعداد قبل إزالتها.",
            )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 5: كشف الأكواد غير المنطقية والثغرات المحاسبية
# ──────────────────────────────────────────────────────────────────────────────


MULTI_TENANT_TABLES: Set[str] = {
    "accounts",
    "items",
    "transactions",
    "vouchers",
    "stock_moves",
    "warehouse_stocks",
    "warehouses",
    "cashboxes",
    "cashbox_moves",
    "employees",
    "employee_ledger",
    "work_shifts",
}


def audit_illogical_and_vulnerabilities(snap: RepoSnapshot, d: DomainResult) -> None:
    # 1. استعلامات SELECT على جداول متعددة المستأجرين قد تنسى workspace_id أو deleted_at
    sql_select_pat = re.compile(
        r"SELECT\s+[^;]{1,360}?\bFROM\s+(" + "|".join(sorted(MULTI_TENANT_TABLES)) + r")\b([^;\"']{0,220})",
        re.I | re.S,
    )
    ws_missing: List[Tuple[str, int, str]] = []
    del_missing: List[Tuple[str, int, str]] = []
    for rel, txt in snap.iter_prefix("lib/data/"):
        if rel.endswith("database.dart") or rel.endswith("snapshot_apply.dart"):
            continue
        for m in sql_select_pat.finditer(txt):
            tbl = m.group(1).lower()
            clause = m.group(2)
            # تخطي الاستعلامات المقيدة بالمعرّف الأساسي المباشر فقط
            if re.search(r"\bWHERE\s+(?:\w+\.)?id\s*=\s*\?", clause, re.I):
                continue
            if "PRAGMA" in m.group(0).upper() or "COUNT(*)" in m.group(0).upper():
                continue
            ln = snap.line_of(rel, m.start())
            window = txt[m.start() : min(len(txt), m.end() + 260)]
            if "workspace_id" not in window:
                ws_missing.append((rel, ln, tbl))
            if tbl in ("items", "accounts", "transactions", "vouchers", "warehouses", "cashboxes", "cashbox_moves", "stock_moves") and "deleted_at" not in window:
                del_missing.append((rel, ln, tbl))

    if not ws_missing:
        d.add_pass()
    else:
        for rel, ln, tbl in ws_missing[:15]:
            d.add(
                SEVERITY_WARN,
                f"استعلام SQLite قد ينقصه شرط workspace_id ({tbl})",
                f"رُصد استعلام SELECT على `{tbl}` بدون ظهور شرط `workspace_id` في النافذة القريبة.",
                location=f"{rel}:{ln}",
                recommendation=f"تحقق من عزل المنشأة (`workspace_id = ?`) لمنع تسرب بيانات بين مساحات العمل.",
            )
        if len(ws_missing) > 15:
            d.add(
                SEVERITY_WARN,
                "إجمالي الاستعلامات بدون workspace_id ظاهر",
                f"تم رصد {len(ws_missing)} استعلاماً مرشحاً للمراجعة (عُرض أول 15).",
            )

    if not del_missing:
        d.add_pass()
    else:
        for rel, ln, tbl in del_missing[:12]:
            d.add(
                SEVERITY_INFO,
                f"استعلام SQLite قد ينقصه شرط المحذوفات deleted_at ({tbl})",
                f"رُصد استعلام SELECT على `{tbl}` بدون ظهور شرط `deleted_at` في النافذة القريبة.",
                location=f"{rel}:{ln}",
                recommendation="راجع هل الاستعلام يحتاج تصفية السجلات المحذوفة منطقياً.",
            )

    # 2. التحقق من وجود حراس منع المبالغ السالبة غير المصرح بها
    neg_guard_found = False
    for rel in ("lib/data/repository.dart", "lib/data/repository_erp.dart", "lib/core/accounting.dart"):
        txt = snap.read(rel)
        if re.search(r"(amount|total|quantity|price)\s*<=?\s*0|isFinite|clamp\(0", txt):
            neg_guard_found = True
    if neg_guard_found:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "ضعف التحقق من المبالغ والكميات السالبة",
            "لم يُرصد فحص واضح للمبالغ/الكميات غير الموجبة أو غير المحدودة في طبقات المستودع والمحاسبة.",
            location="lib/data/repository.dart",
        )

    # 3. التحقق من وجود دوال تقريب مالي منضبطة ورصد العمليات العشرية الحساسة
    rounding_helpers = ("roundMoney", "roundCost", "roundQty", "roundValuation", "roundMoneyWithMode")
    core_has_rounding = any(
        any(h in txt for h in rounding_helpers)
        for rel, txt in snap.iter_prefix("lib/core/")
    )
    if core_has_rounding:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "غياب دوال التقريب المالي القياسية في lib/core/",
            "لم يُعثر على roundMoney أو roundCost أو roundQty في النواة المحاسبية.",
            location="lib/core/",
        )

    unrounded_hits: List[Tuple[str, int, str]] = []
    money_calc_pat = re.compile(
        r"([a-zA-Z0-9_]*(?:amount|total|price|balance|subtotal|cost)[a-zA-Z0-9_]*)\s*=\s*([^;\n]*(?:\*|/)[^;\n]+);",
        re.I,
    )
    for rel, txt in snap.iter_prefix("lib/data/"):
        if rel.startswith("lib/data/sync/"):
            continue
        for m in money_calc_pat.finditer(txt):
            rhs = m.group(2)
            if any(h in rhs for h in rounding_helpers) or "toStringAsFixed" in rhs:
                continue
            if "1000" in rhs or "1024" in rhs or "width" in rhs.lower() or "duration" in rhs.lower():
                continue
            ln = snap.line_of(rel, m.start())
            unrounded_hits.append((rel, ln, m.group(1)))

    if not unrounded_hits:
        d.add_pass()
    else:
        for rel, ln, var in unrounded_hits[:12]:
            d.add(
                SEVERITY_INFO,
                f"حساب مالي عشري مرشّح للتحقق من التقريب: {var}",
                f"المتغير `{var}` يُحسب بالضرب/القسمة بدون استدعاء تقريب مالي ظاهر في نفس السطر.",
                location=f"{rel}:{ln}",
                recommendation="تأكد من تمرير النتيجة عبر Fmt.roundMoney أو StockLedgerMath قبل الحفظ أو العرض.",
            )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 6: كشف النوافذ المكررة والإعدادات الوهمية
# ──────────────────────────────────────────────────────────────────────────────


def audit_duplicate_ui_and_mock_settings(snap: RepoSnapshot, d: DomainResult) -> None:
    # 1. رصد عناوين الحوارات/النوافذ المكررة حرفياً في أكثر من ملف واجهة
    title_locations: Dict[str, List[Tuple[str, int]]] = collections.defaultdict(list)
    title_pat = re.compile(r"AlertDialog\s*\([^)]{0,240}?title\s*:\s*(?:const\s*)?Text\(\s*['\"]([^'\"]{6,60})['\"]", re.S)
    for rel, txt in snap.iter_prefix("lib/ui/"):
        for m in title_pat.finditer(txt):
            t = m.group(1).strip()
            if "$" in t or len(t) < 6:
                continue
            title_locations[t].append((rel, snap.line_of(rel, m.start())))

    dup_titles = [(t, locs) for t, locs in title_locations.items() if len({p for p, _ in locs}) > 1]
    if not dup_titles:
        d.add_pass()
    else:
        for t, locs in sorted(dup_titles, key=lambda x: -len(x[1]))[:12]:
            loc_str = " | ".join(f"{p}:{ln}" for p, ln in locs[:4])
            d.add(
                SEVERITY_INFO,
                f"عنوان حوار مكرر في أكثر من ملف: «{t}»",
                f"ظهر العنوان نفسه في {len(locs)} مواضع مختلفة وقد يشير لتكرار نافذة أو رسالة.",
                location=loc_str,
                recommendation="وحّد الحوار في مكوّن مشترك إذا كان يؤدي نفس الوظيفة.",
            )

    # 2. كشف الإعدادات الوهمية: مفاتيح تُكتب في lib/ui/ ولا تُقرأ فعلياً خارج ملف الكتابة
    written_keys: Dict[str, List[Tuple[str, int]]] = collections.defaultdict(list)
    set_key_pat = re.compile(r"set(?:Synced)?Setting\s*\(\s*['\"]([a-zA-Z0-9_.\-]+)['\"]")
    for rel, txt in snap.iter_prefix("lib/ui/"):
        for m in set_key_pat.finditer(txt):
            k = m.group(1).strip()
            written_keys[k].append((rel, snap.line_of(rel, m.start())))

    mock_settings: List[Tuple[str, str, int]] = []
    for key, locs in sorted(written_keys.items()):
        # نتحقق من وجود المفتاح في أي ملف خارج ملفات الكتابة نفسها، أو أكثر من مرة في غير موضع setSetting
        found_elsewhere = False
        for rel, txt in snap.dart_files.items():
            # تجاهل أسطر الكتابة المباشرة للمفتاح نفسه
            cleaned = re.sub(
                rf"set(?:Synced)?Setting\s*\(\s*['\"]{re.escape(key)}['\"]",
                "",
                txt,
            )
            if f"'{key}'" in cleaned or f'"{key}"' in cleaned:
                found_elsewhere = True
                break
        if not found_elsewhere:
            mock_settings.append((key, locs[0][0], locs[0][1]))

    if not mock_settings:
        d.add_pass()
    else:
        for key, rel, ln in mock_settings[:20]:
            d.add(
                SEVERITY_WARN,
                f"إعداد محتمل غير مفعّل (وهمي/يتيم): {key}",
                f"المفتاح `{key}` يُكتب من الواجهة لكنه لا يظهر كمقروء في كود العمليات أو المنطق التشغيلي.",
                location=f"{rel}:{ln}",
                recommendation=f"اربط المفتاح `{key}` بالمنطق الفعلي أو أزل خياره من الواجهة إن لم يعد مطلوباً.",
            )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 7: فحص دورة حياة الحساب وتسجيل الدخول
# ──────────────────────────────────────────────────────────────────────────────


def audit_account_lifecycle(snap: RepoSnapshot, d: DomainResult) -> None:
    dev_id_src = snap.read("lib/data/sync/device_id.dart")
    dev_reg_src = snap.read("lib/data/sync/device_registry.dart")

    # 1. ثبات بصمة الجهاز ومنع توليد معرفات عشوائية متكررة ترفع عداد الترخيص
    if dev_id_src and ("SharedPreferences" in dev_id_src or "secure" in dev_id_src.lower() or "persist" in dev_id_src.lower()):
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "تحقق من ثبات تخزين معرف الجهاز",
            "لم يُرصد تخزين دائم واضح لمعرف الجهاز في device_id.dart.",
            location="lib/data/sync/device_id.dart",
        )

    random_id_pat = re.compile(r"(Random\.secure|Uuid\(\)\.v4|generateRandomDeviceId)")
    for rel, txt in (
        ("lib/data/sync/device_id.dart", dev_id_src),
        ("lib/data/sync/device_registry.dart", dev_reg_src),
    ):
        for m in random_id_pat.finditer(txt):
            d.add(
                SEVERITY_INFO,
                "رصد مولّد عشوائي داخل ملف هوية الجهاز",
                f"يستخدم `{rel}` الدالة `{m.group(1)}` — تأكد أنها لا تُستدعى إلا عند التأسيس الأول ولا تستبدل البصمة الدائمة.",
                location=f"{rel}:{snap.line_of(rel, m.start())}",
                recommendation="اربط هوية العضو ببريده وهاتفه/بصمته الدائمة لمنع تكرار الأجهزة في الترخيص.",
            )

    # 2. المسح الجذري للرموز المؤقتة وقفل اتصال SQLite عند تسجيل الخروج
    logout_files = [
        "lib/ui/logout_flow.dart",
        "lib/data/sync/firebase_auth_service.dart",
        "lib/data/sync/google_auth_service.dart",
    ]
    prefs_cleared = False
    db_closed = False
    for rel in logout_files:
        txt = snap.read(rel)
        if not txt:
            continue
        if any(tok in txt for tok in ("prefs.clear", "prefs.remove", "SharedPreferences", "clearSession")):
            prefs_cleared = True
        if any(tok in txt for tok in ("closeDatabase", "db.close", ".close()", "resetInstance")):
            db_closed = True
    if prefs_cleared:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "نقص مسح مفاتيح الجلسة عند تسجيل الخروج",
            "لم يُرصد مسح واضح لـ SharedPreferences في مسارات تسجيل الخروج.",
            location="lib/ui/logout_flow.dart",
            recommendation="نفّذ مسحاً جذرياً لكافة مفاتيح الجلسة والرموز المؤقتة عند تسجيل الخروج.",
        )

    if db_closed:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "عدم إغلاق اتصال قاعدة البيانات عند تسجيل الخروج",
            "لم يُرصد إغلاق صريح لاتصال SQLite في مسارات تسجيل الخروج.",
            location="lib/ui/logout_flow.dart",
            recommendation="أغلق اتصال قاعدة البيانات فوراً عند تسجيل الخروج ثم أعد التوجيه لشاشة البداية.",
        )

    # 3. التحقق من أن شاشة logout_flow أو signOut تعيد التوجيه لشاشة البداية
    lf_src = snap.read("lib/ui/logout_flow.dart")
    if lf_src and ("pushAndRemoveUntil" in lf_src or "Navigator" in lf_src or "bump(" in lf_src):
        d.add_pass()
    else:
        d.add(
            SEVERITY_INFO,
            "تحقق من إعادة التوجيه القسري بعد تسجيل الخروج",
            "راجع logout_flow.dart للتأكد من تفريغ مكدّس الشاشات والعودة لشاشة البداية.",
            location="lib/ui/logout_flow.dart",
        )


# ──────────────────────────────────────────────────────────────────────────────
# المحور 8: فحص المنطق المحاسبي الشامل (ثابت + SQLite للقراءة فقط إن توفرت)
# ──────────────────────────────────────────────────────────────────────────────


def audit_accounting_logic(snap: RepoSnapshot, d: DomainResult, db_path: Optional[pathlib.Path]) -> None:
    db_src = snap.read("lib/core/database.dart")
    repo_src = snap.read("lib/data/repository.dart")
    erp_src = snap.read("lib/data/repository_erp.dart")
    ar_src = snap.read("lib/data/sync/apply_remote.dart")
    sle_src = snap.read("lib/data/sync/stock_ledger_engine.dart")

    # 1. مشغّلات عدم تعديل/حذف دفتر حركات المخزون
    for trig in ("trg_stock_moves_no_update", "trg_stock_moves_no_delete"):
        if trig in db_src:
            d.add_pass()
        else:
            d.add(
                SEVERITY_CRIT,
                f"مشغّل حماية دفتر المخزون مفقود: {trig}",
                f"لم يُعثر على تعريف `{trig}` في lib/core/database.dart.",
                location="lib/core/database.dart",
            )

    # 2. التحقق من وجود منطق المطابقة الثلاثية للمخزون وفصل WAC
    if "previewInventoryReconciliation" in ar_src and "baselineCurrentInventoryAsTruth" in repo_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "نقص إحدى دوال مطابقة/خط أساس المخزون",
            "تحقق من وجود previewInventoryReconciliation وbaselineCurrentInventoryAsTruth.",
        )

    if "StockLedgerStore" in sle_src and "item_valuations" in sle_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "تحقق من فصل طبقة تقييم المخزون WAC",
            "لم يُرصد استخدام item_valuations داخل stock_ledger_engine.dart.",
            location="lib/data/sync/stock_ledger_engine.dart",
        )

    # 3. التحقق من الحفاظ على الرصيد الافتتاحي للصناديق وحركاتها
    if "opening_balance" in (repo_src + erp_src + db_src) and "cashbox_moves" in (repo_src + erp_src):
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "تحقق من بنية الرصيد الافتتاحي وحركات الصناديق",
            "لم يُتحقق من وجود opening_balance وcashbox_moves معاً في طبقة المستودع والمخطط.",
        )

    # 4. التحقق من الورديات والرواتب
    if "work_shifts" in db_src and "employee_ledger" in (erp_src + repo_src):
        d.add_pass()
    else:
        d.add(
            SEVERITY_WARN,
            "تحقق من اكتمال جداول الورديات والرواتب",
            "لم يُعثر على الربط الكامل بين work_shifts وemployee_ledger.",
        )

    # 5. فحص VACUUM INTO + Safety_Snapshot_Before_Restore في محرك النسخ الاحتياطي
    bk_src = snap.read("lib/data/backup_engine.dart")
    if "VACUUM INTO" in bk_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "غياب VACUUM INTO في محرك النسخ الاحتياطي",
            "قد لا تُدمج ملفات WAL قبل التصدير بدون استخدام VACUUM INTO.",
            location="lib/data/backup_engine.dart",
        )
    if "Safety_Snapshot_Before_Restore" in bk_src:
        d.add_pass()
    else:
        d.add(
            SEVERITY_CRIT,
            "غياب لقطة الأمان الصامتة قبل الاستعادة",
            "لم يُرصد وجود Safety_Snapshot_Before_Restore داخل backup_engine.dart.",
            location="lib/data/backup_engine.dart",
        )

    # 6. فحص حي للقراءة فقط عند تمرير --db
    if db_path is not None:
        conn = open_sqlite_readonly(db_path)
        try:
            cur = conn.cursor()
            cur.execute("SELECT name FROM sqlite_master WHERE type='table'")
            existing = {r[0] for r in cur.fetchall()}

            # المطابقة الثلاثية للمخزون
            if {"items", "warehouse_stocks"}.issubset(existing):
                cur.execute(
                    """
                    SELECT i.id, i.name, COALESCE(i.quantity, 0),
                           COALESCE(SUM(ws.quantity), 0)
                    FROM items i
                    JOIN warehouse_stocks ws ON ws.item_id = i.id
                    WHERE COALESCE(TRIM(i.deleted_at), '') = ''
                    GROUP BY i.id
                    HAVING ABS(COALESCE(i.quantity, 0) - COALESCE(SUM(ws.quantity), 0)) > 0.001
                    """
                )
                mismatches = cur.fetchall()
                if mismatches:
                    sample = ", ".join(f"#{r[0]}({r[1]}: صنف={r[2]} / مخازن={r[3]})" for r in mismatches[:5])
                    d.add(
                        SEVERITY_CRIT,
                        f"عدم تطابق بين items وwarehouse_stocks ({len(mismatches)} صنف)",
                        f"أمثلة: {sample}",
                        location=f"{db_path.name}:items/warehouse_stocks",
                        recommendation="راجع فروقات المخزون من حوار إعادة المطابقة أو اعتمد المخزون الحالي كخط أساس.",
                    )
                else:
                    d.add_pass()

            # فحص حركات المخزون اليتيمة
            if {"stock_moves", "items"}.issubset(existing):
                cur.execute(
                    """
                    SELECT COUNT(*) FROM stock_moves sm
                    LEFT JOIN items i ON i.id = sm.item_id
                    WHERE i.id IS NULL AND COALESCE(TRIM(sm.deleted_at), '') = ''
                    """
                )
                orphan_moves = int(cur.fetchone()[0] or 0)
                if orphan_moves > 0:
                    d.add(
                        SEVERITY_WARN,
                        "حركات مخزون يتيمة بدون صنف مرجعي",
                        f"وُجد {orphan_moves} حركة في stock_moves لا يقابلها صف في items.",
                        location=f"{db_path.name}:stock_moves",
                    )
                else:
                    d.add_pass()

            # مطابقة الصناديق وحركات النقدية
            if {"cashboxes", "cashbox_moves"}.issubset(existing):
                cur.execute(
                    """
                    SELECT c.id, c.name, COALESCE(c.opening_balance, 0),
                           COALESCE(c.balance, 0),
                           COALESCE(SUM(CASE WHEN cm.kind = 'in' THEN cm.amount WHEN cm.kind = 'out' THEN -cm.amount ELSE 0 END), 0)
                    FROM cashboxes c
                    LEFT JOIN cashbox_moves cm ON cm.cashbox_id = c.id AND COALESCE(TRIM(cm.deleted_at), '') = ''
                    WHERE COALESCE(TRIM(c.deleted_at), '') = ''
                    GROUP BY c.id
                    """
                )
                cb_issues = []
                for cid, cname, ob, bal, net in cur.fetchall():
                    expected = round(float(ob) + float(net), 4)
                    if abs(float(bal) - expected) > 0.01:
                        cb_issues.append(f"#{cid}({cname}: مسجّل={bal} / متوقع={expected})")
                if cb_issues:
                    d.add(
                        SEVERITY_CRIT,
                        f"اختلاف رصيد الصناديق عن دفتر الحركات ({len(cb_issues)} صندوق)",
                        "أمثلة: " + ", ".join(cb_issues[:5]),
                        location=f"{db_path.name}:cashboxes/cashbox_moves",
                        recommendation="استخدم أداة معاينة وإعادة بناء دفتر الصندوق بأمان مع لقطة أمان مسبقة.",
                    )
                else:
                    d.add_pass()

            # فحص سطور فواتير يتيمة
            if {"transaction_items", "transactions"}.issubset(existing):
                cur.execute(
                    """
                    SELECT COUNT(*) FROM transaction_items ti
                    LEFT JOIN transactions t ON t.id = ti.tx_id
                    WHERE t.id IS NULL
                    """
                )
                orphan_ti = int(cur.fetchone()[0] or 0)
                if orphan_ti > 0:
                    d.add(
                        SEVERITY_WARN,
                        "سطور فواتير يتيمة في transaction_items",
                        f"وُجد {orphan_ti} سطر لا يقابله رأس فاتورة في transactions.",
                        location=f"{db_path.name}:transaction_items",
                    )
                else:
                    d.add_pass()
        finally:
            conn.close()


# ──────────────────────────────────────────────────────────────────────────────
# تنسيق التقرير العربي وإخراجه
# ──────────────────────────────────────────────────────────────────────────────


def build_report(
    domains: List[DomainResult],
    root: pathlib.Path,
    db_path: Optional[pathlib.Path],
) -> Tuple[str, Dict[str, object]]:
    total_passed = sum(x.passed for x in domains)
    total_crit = sum(x.crit_count for x in domains)
    total_warn = sum(x.warn_count for x in domains)
    total_info = sum(x.info_count for x in domains)
    weighted_total = total_passed + total_crit + total_warn
    health_pct = (total_passed / weighted_total * 100.0) if weighted_total > 0 else 100.0
    now_str = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")

    lines: List[str] = [
        "══════════════════════════════════════════════════════════════════════════════",
        "تقرير محرك التدقيق الشامل والفاحص الذري للمنظومة — almohaseb-plus",
        "══════════════════════════════════════════════════════════════════════════════",
        f"تاريخ الفحص  : {now_str}",
        f"مسار المستودع: {root}",
        f"قاعدة البيانات: {db_path if db_path else 'فحص ساكن للشيفرة فقط (Read-Only)'}",
        "──────────────────────────────────────────────────────────────────────────────",
        "1) الملخص التنفيذي",
        "──────────────────────────────────────────────────────────────────────────────",
        f"- نسبة السلامة الإجمالية : {health_pct:.1f}%",
        f"- البنود السليمة         : {total_passed}",
        f"- الملاحظات الحرجة       : {total_crit}",
        f"- التحذيرات              : {total_warn}",
        f"- المعلومات والاقتراحات  : {total_info}",
        "",
    ]

    for dom in domains:
        lines.append("──────────────────────────────────────────────────────────────────────────────")
        lines.append(
            f"المحور {dom.index}: {dom.name}  "
            f"[سليم: {dom.passed} | حرج: {dom.crit_count} | تحذير: {dom.warn_count} | معلومة: {dom.info_count}]"
        )
        lines.append("──────────────────────────────────────────────────────────────────────────────")
        if not dom.findings:
            lines.append("  ✓ لا توجد ملاحظات — جميع البنود المفحوصة سليمة.")
        else:
            for f in dom.findings:
                loc = f" [{f.location}]" if f.location else ""
                lines.append(f"  - ({f.severity}) {f.title}{loc}")
                lines.append(f"    {f.detail}")
                if f.recommendation:
                    lines.append(f"    توصية: {f.recommendation}")
        lines.append("")

    # التوصيات الهندسية المباشرة
    lines.append("──────────────────────────────────────────────────────────────────────────────")
    lines.append("خاتمة: التوصيات الهندسية المباشرة للعلاج")
    lines.append("──────────────────────────────────────────────────────────────────────────────")
    if total_crit > 0:
        lines.append(f"1. أولوية قصوى: معالجة الملاحظات الحرجة ({total_crit}) فوراً قبل أي إصدار إنتاجي.")
    else:
        lines.append("1. لا توجد ملاحظات حرجة مفتوحة حالياً — حافظ على اختبارات التحليل والحراس الدائمين.")
    if total_warn > 0:
        lines.append(f"2. أولوية متوسطة: مراجعة التحذيرات ({total_warn}) خصوصاً عزل workspace_id ومفاتيح الإعدادات اليتيمة.")
    else:
        lines.append("2. صفر تحذيرات مفتوحة في الفحوصات الساكنة الحالية.")
    if total_info > 0:
        lines.append(f"3. تحسين مستمر: جدولة مراجعة البنود المعلوماتية ({total_info}) مثل الأكواد غير المستوردة والتقريب المالي.")
    lines.append("4. شغّل هذا الفاحص اختيارياً عبر ./run_audit.sh أو يدوياً من GitHub Actions وقت الحاجة (مع تمرير --db عند تدقيق لقطة محل).")
    lines.append("══════════════════════════════════════════════════════════════════════════════")

    payload: Dict[str, object] = {
        "generated_at_utc": now_str,
        "repo_root": str(root),
        "db_path": str(db_path) if db_path else None,
        "read_only": True,
        "summary": {
            "health_percent": round(health_pct, 2),
            "passed": total_passed,
            "critical": total_crit,
            "warnings": total_warn,
            "info": total_info,
        },
        "domains": [dom.to_dict() for dom in domains],
    }
    return "\n".join(lines) + "\n", payload


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="محرك التدقيق الشامل والفاحص الذري لمنظومة المحاسب بلاس (Read-Only).",
    )
    parser.add_argument(
        "--root",
        default=str(pathlib.Path(__file__).resolve().parent.parent),
        help="مسار جذر مستودع almohaseb-plus (الافتراضي: المجلد الأب لـ scripts/).",
    )
    parser.add_argument(
        "--db",
        default=None,
        help="مسار اختياري لملف SQLite لتدقيقه بوضع القراءة فقط (?mode=ro).",
    )
    parser.add_argument(
        "--output",
        default=None,
        help="حفظ التقرير النصي العربي في هذا المسار.",
    )
    parser.add_argument(
        "--json",
        default=None,
        help="حفظ مخرجات الفحص المنظمة بصيغة JSON في هذا المسار.",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="إرجاع رمز خروج 1 عند وجود ملاحظة حرجة واحدة أو أكثر.",
    )
    args = parser.parse_args(argv)

    root = pathlib.Path(args.root).resolve()
    db_path = pathlib.Path(args.db).resolve() if args.db else None
    snap = RepoSnapshot(root)

    domains = [
        DomainResult(1, "آلية المزامنة والعمليات غير المتزامنة"),
        DomainResult(2, "استرجاع اللقطات السحابية للأجهزة وبيانات العميل"),
        DomainResult(3, "الصلاحيات والأدوار وحماية البيانات المالية"),
        DomainResult(4, "كشف الأكواد الميتة والمهملة (Dead & Unused Code)"),
        DomainResult(5, "الأكواد غير المنطقية والثغرات المحاسبية"),
        DomainResult(6, "كشف النوافذ المكررة والإعدادات الوهمية"),
        DomainResult(7, "دورة حياة الحساب وتسجيل الدخول"),
        DomainResult(8, "المنطق المحاسبي الشامل والمطابقات"),
    ]

    if snap.load_errors:
        for err in snap.load_errors:
            domains[0].add(SEVERITY_WARN, "ملاحظة أثناء قراءة ملفات الشيفرة", err)

    safe_run_domain(domains[0], lambda d: audit_sync_mechanism(snap, d, db_path))
    safe_run_domain(domains[1], lambda d: audit_snapshot_recovery(snap, d))
    safe_run_domain(domains[2], lambda d: audit_permissions_and_roles(snap, d))
    safe_run_domain(domains[3], lambda d: audit_dead_code(snap, d))
    safe_run_domain(domains[4], lambda d: audit_illogical_and_vulnerabilities(snap, d))
    safe_run_domain(domains[5], lambda d: audit_duplicate_ui_and_mock_settings(snap, d))
    safe_run_domain(domains[6], lambda d: audit_account_lifecycle(snap, d))
    safe_run_domain(domains[7], lambda d: audit_accounting_logic(snap, d, db_path))

    report_text, report_json = build_report(domains, root, db_path)
    print(report_text, end="")

    if args.output:
        out_p = pathlib.Path(args.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(report_text, encoding="utf-8")

    if args.json:
        json_p = pathlib.Path(args.json)
        json_p.parent.mkdir(parents=True, exist_ok=True)
        json_p.write_text(json.dumps(report_json, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    if args.strict and report_json["summary"]["critical"] > 0:  # type: ignore[index]
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
