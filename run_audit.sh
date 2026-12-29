#!/usr/bin/env bash
# تشغيل سريع لمحرك التدقيق الشامل والفاحص الذري (عند الطلب فقط — Read-Only).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHON_BIN="${PYTHON_BIN:-python3}"

if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
  echo "خطأ: python3 غير متوفر في البيئة." >&2
  exit 1
fi

exec "$PYTHON_BIN" "$SCRIPT_DIR/scripts/system_deep_audit.py" --root "$SCRIPT_DIR" "$@"
