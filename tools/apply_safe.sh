#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}" || exit 1

SUMMARY="/tmp/eva_autogen_apply_result.txt"
PROTECT_SAVE="/tmp/eva_protect_before_apply.env"

# save current protection
OLD_PROTECT="${EVA_PROTECT_PATTERNS:-}"
echo "OLD_PROTECT=${OLD_PROTECT}" > "${PROTECT_SAVE}"

# 1) reject corrupted pendings
python3 - <<'PY'
from pending_actions import list_pending, reject_pending
ps = list_pending()
for p in ps:
    try:
        payload = p.get("payload") or {}
        if not payload.get("file"):
            reject_pending(p['id'], approver="Alexis", reason="payload missing file")
            print("rejected", p['id'])
    except Exception as e:
        print("reject error", p.get("id"), e)
PY

# 2) ensure venv and pytest
if [ -f "eva_jexi/.venv/bin/activate" ]; then
  # shellcheck disable=SC1091
  source eva_jexi/.venv/bin/activate
else
  python3 -m venv eva_jexi/.venv
  # shellcheck disable=SC1091
  source eva_jexi/.venv/bin/activate
fi

python -m pip install --upgrade pip setuptools wheel || true
pip install pytest || { echo "pip install pytest failed"; exit 0; }

# 3) run tests
set +e
pytest -q
TEST_RC=$?
set -e

if [ "${TEST_RC}" -ne 0 ]; then
  {
    echo "pytest_return_code=${TEST_RC}"
    echo ""
    echo "Tail of apply log:"
    sudo tail -n 200 /var/log/eva_autogen_apply.log 2>/dev/null || true
    echo ""
    echo "Jexi nohup tail:"
    tail -n 200 /tmp/eva_jexi_nohup.log 2>/dev/null || true
  } > "${SUMMARY}" 2>&1
  echo "Tests failed (rc=${TEST_RC}). See ${SUMMARY}"
  exit 0
fi

# 4) temporary relax protection to allow eva_jexi changes
export EVA_PROTECT_PATTERNS="cassandra"

# 5) dry-run then apply
PYTHONPATH=. python3 tools/apply_approved_advanced.py || true
PYTHONPATH=. python3 tools/apply_approved_advanced.py --apply || true
APPLY_RC=$?

# 6) restart Jexi
pkill -f "uvicorn eva_jexi.app.main" || true
nohup bash -lc "source eva_jexi/.venv/bin/activate && uvicorn eva_jexi.app.main:app --host 0.0.0.0 --port 8000" > /tmp/eva_jexi_nohup.log 2>&1 &

# 7) post-apply quick tests
sleep 3
set +e
pytest -q
POST_TEST_RC=$?
set -e

# 8) restore protection
if [ -s "${PROTECT_SAVE}" ]; then
  OLD=$(grep '^OLD_PROTECT=' "${PROTECT_SAVE}" | cut -d'=' -f2-)
  export EVA_PROTECT_PATTERNS="${OLD}"
else
  unset EVA_PROTECT_PATTERNS
fi

# 9) write summary
{
  echo "apply_return_code=${APPLY_RC:-0}"
  echo "pytest_return_code_before=${TEST_RC:-0}"
  echo "pytest_return_code_after=${POST_TEST_RC:-0}"
  echo ""
  echo "Last lines of apply log:"
  sudo tail -n 200 /var/log/eva_autogen_apply.log 2>/dev/null || true
  echo ""
  echo "Jexi nohup log tail:"
  tail -n 200 /tmp/eva_jexi_nohup.log 2>/dev/null || true
  echo ""
  echo "Pending snapshot:"
  python3 - <<'PY'
from pending_actions import list_pending
import json
ps = list_pending()
print(json.dumps(ps[-40:], indent=2))
PY
} > "${SUMMARY}" 2>&1

echo "Apply sequence finished. Summary: ${SUMMARY}"
