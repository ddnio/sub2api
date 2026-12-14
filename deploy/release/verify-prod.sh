#!/usr/bin/env bash
# Read-only production preflight & post-switch verification for NanaFox Router.
# NEVER modifies production state and NEVER prints secrets/passwords.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

MODE="${1:-}"
shift || true

SSH_HOST="tmhhost"
DB_NAME="sub2api"
LOCAL_DIST="$REPO_ROOT/backend/internal/web/dist"
BASELINE_FILE="${HOME}/.cache/sub2api-release/prod-baseline.json"
MAX_BASELINE_AGE_HOURS=24
SKIP_JS_CHECK=0
EXPECT_IMAGE=""
ROUTER_URL="https://router.nanafox.com"
STUDIO_URL="https://studio.nanafox.com"

usage() {
  cat <<'EOF'
Usage:
  verify-prod.sh preflight [--host tmhhost] [--db sub2api] [--baseline ~/.cache/sub2api-release/prod-baseline.json]
  verify-prod.sh post-switch [--host tmhhost] [--db sub2api] [--baseline ~/.cache/sub2api-release/prod-baseline.json] --expect-image <sha256:...> [--max-baseline-age-hours 24] [--local-dist <path>] [--skip-js-check]

Modes:
  preflight     Read-only: runs check-router-production.py, prints disk/memory/allowlisted env/revision,
                migration count & checksum fingerprint, usage_logs size, financial/row baseline,
                and writes baseline JSON to --baseline for post-switch comparison.
  post-switch   Read-only: re-runs check-router-production.py, asserts 0 restarts & OOMKilled=false,
                checks error logs, checks public endpoints (200/401), verifies served entry JS filename
                and SHA256 against --local-dist (default: backend/internal/web/dist), and compares
                DB financial/row counts & pre-existing migration checksums against --baseline.
                --expect-image is required: the running image must equal it and differ from the baseline.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) SSH_HOST="$2"; shift 2 ;;
    --db) DB_NAME="$2"; shift 2 ;;
    --local-dist) LOCAL_DIST="$2"; shift 2 ;;
    --baseline) BASELINE_FILE="$2"; shift 2 ;;
    --max-baseline-age-hours) MAX_BASELINE_AGE_HOURS="$2"; shift 2 ;;
    --skip-js-check) SKIP_JS_CHECK=1; shift ;;
    --expect-image) EXPECT_IMAGE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ "$MODE" != "preflight" && "$MODE" != "post-switch" ]]; then
  usage
  exit 2
fi

run_remote_check_script() {
  echo "[1] Running deploy/check-router-production.py on $SSH_HOST ..."
  # Docker on the host requires root; sudo -n fails fast instead of prompting.
  ssh "$SSH_HOST" 'sudo -n python3 -' < "$REPO_ROOT/deploy/check-router-production.py"
}

collect_remote_snapshot_json() {
  local out_file="$1"
  ssh "$SSH_HOST" "sudo -n bash -s -- '$DB_NAME'" <<'REMOTE_EOF' > "$out_file"
set -euo pipefail
DB_NAME="$1"

DISK_FREE=$(df -h / | awk 'NR==2 {print $4}')
# Only the fields we read: the full inspect output carries secrets in Config.Env,
# and it is passed to python3 on the command line (visible in ps).
CONTAINER_JSON=$(docker inspect nanafox-router-formal-router --format '{"Image":{{json .Image}},"RestartCount":{{json .RestartCount}},"State":{{json .State}},"Config":{"Labels":{{json .Config.Labels}}}}')
ALLOWED_ENV=$(docker inspect nanafox-router-formal-router --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^(GOMEMLIMIT|GATEWAY_REQUEST_BODY_MEMORY_BUDGET_BYTES|TZ|GIN_MODE)=' || true)
STATS_LINE=$(docker stats --no-stream --format '{{.MemUsage}}|{{.MemPerc}}|{{.CPUPerc}}' nanafox-router-formal-router)

DB_USER=$(docker exec nanafox-router-formal-postgres sh -c 'printf "%s" "${POSTGRES_USER:-postgres}"')
# POSTGRES_DB on this container is migration_admin, not the Router database,
# so the database name is explicit (--db, default sub2api).

# NOTE: docker exec -i is REQUIRED so psql receives the SQL heredoc on stdin.
DB_JSON=$(docker exec -i nanafox-router-formal-postgres psql -U "$DB_USER" -d "$DB_NAME" -tAq -v ON_ERROR_STOP=1 <<'SQL'
SET default_transaction_read_only = on;
SELECT json_build_object(
  'db_name', current_database(),
  'db_size', pg_size_pretty(pg_database_size(current_database())),
  'migrations_count', (SELECT count(*) FROM schema_migrations),
  'last_migration', (SELECT max(filename) FROM schema_migrations),
  'migrations_fingerprint', (SELECT md5(string_agg(filename || ':' || coalesce(checksum, ''), E'\n' ORDER BY filename)) FROM schema_migrations),
  'migrations_map', (SELECT coalesce(json_object_agg(filename, coalesce(checksum, '')), '{}'::json) FROM schema_migrations),
  'usage_logs_total', (SELECT pg_size_pretty(pg_total_relation_size('usage_logs'))),
  'usage_logs_heap', (SELECT pg_size_pretty(pg_relation_size('usage_logs'))),
  'usage_logs_est_rows', (SELECT reltuples::bigint FROM pg_class WHERE relname = 'usage_logs'),
  'active_users', (SELECT count(*) FROM users WHERE deleted_at IS NULL),
  'total_balance', (SELECT coalesce(sum(balance), 0)::text FROM users WHERE deleted_at IS NULL),
  'active_accounts', (SELECT count(*) FROM accounts WHERE deleted_at IS NULL),
  'active_groups', (SELECT count(*) FROM groups WHERE deleted_at IS NULL),
  'active_api_keys', (SELECT count(*) FROM api_keys WHERE deleted_at IS NULL),
  'payment_orders', (SELECT count(*) FROM payment_orders)
)::text;
SQL
)

python3 - "$DISK_FREE" "$STATS_LINE" "$CONTAINER_JSON" "$DB_JSON" "$ALLOWED_ENV" <<'PY'
import datetime, json, sys
disk_free, stats_line, c_raw, db_raw, env_raw = sys.argv[1:6]
c = json.loads(c_raw)
db = json.loads(db_raw.strip())
env_map = {}
for item in env_raw.splitlines():
    if "=" in item:
        k, v = item.split("=", 1)
        env_map[k] = v
labels = c.get("Config", {}).get("Labels") or {}
out = {
    "collected_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "disk_free": disk_free,
    "image": c.get("Image"),
    "version_label": labels.get("org.opencontainers.image.version") or labels.get("version"),
    "revision_label": labels.get("org.opencontainers.image.revision") or labels.get("revision"),
    "status": c.get("State", {}).get("Status"),
    "running": c.get("State", {}).get("Running"),
    "restarts": c.get("RestartCount"),
    "oom_killed": c.get("State", {}).get("OOMKilled"),
    "started_at": c.get("State", {}).get("StartedAt"),
    "stats": stats_line,
    "env": env_map,
    "db": db,
}
print(json.dumps(out, indent=2, sort_keys=True))
PY
REMOTE_EOF
}

if [[ "$MODE" == "preflight" ]]; then
  echo "=== Production Read-Only Preflight ($SSH_HOST) ==="
  run_remote_check_script
  echo "[2] Collecting read-only snapshot -> $BASELINE_FILE ..."
  mkdir -p "$(dirname "$BASELINE_FILE")"
  collect_remote_snapshot_json "$BASELINE_FILE"
  cat "$BASELINE_FILE"
  echo "=== Preflight Complete (baseline saved to $BASELINE_FILE) ==="
  exit 0
fi

# post-switch mode
if [[ -z "$EXPECT_IMAGE" ]]; then
  echo "[FAIL] post-switch requires --expect-image <candidate image ID>" >&2
  exit 2
fi
echo "=== Production Post-Switch Verification ($SSH_HOST) ==="
run_remote_check_script

POST_FILE="$(mktemp "/tmp/sub2api-prod-post-XXXXXX.json")"
trap 'rm -f "$POST_FILE"' EXIT

echo "[2] Collecting post-switch snapshot ..."
collect_remote_snapshot_json "$POST_FILE"
cat "$POST_FILE"

echo "[3] Asserting container health & comparing against baseline ..."
python3 - "$POST_FILE" "$BASELINE_FILE" "$EXPECT_IMAGE" "$MAX_BASELINE_AGE_HOURS" <<'PY'
import datetime, decimal, json, math, os, sys
post = json.load(open(sys.argv[1]))
errors = []

try:
    max_age_hours = float(sys.argv[4])
    if not math.isfinite(max_age_hours) or max_age_hours <= 0:
        raise ValueError("non-positive or non-finite")
except ValueError:
    errors.append(f"Invalid --max-baseline-age-hours: {sys.argv[4]}")
    max_age_hours = 24.0

if not post.get("running"):
    errors.append("Router container is not running")
if post.get("restarts", 1) != 0:
    errors.append(f"Router RestartCount={post.get('restarts')} (expected 0)")
if post.get("oom_killed"):
    errors.append("Router OOMKilled=true")
if post.get("image") != sys.argv[3]:
    errors.append(f"Router image {post.get('image')} != expected {sys.argv[3]}")

base_path = sys.argv[2]
if os.path.isfile(base_path):
    base = json.load(open(base_path))
    ts_raw = base.get("collected_at_utc")
    post_ts_raw = post.get("collected_at_utc")
    if not ts_raw or not post_ts_raw:
        errors.append(f"Baseline/post snapshot is missing collected_at_utc; re-run preflight right before switching")
    else:
        try:
            collected_at = datetime.datetime.strptime(ts_raw, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
            post_at = datetime.datetime.strptime(post_ts_raw, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
            age_seconds = (post_at - collected_at).total_seconds()
            age_hours = age_seconds / 3600.0
            if age_seconds < 0:
                errors.append(f"Baseline timestamp ({ts_raw}) is later than post-switch snapshot ({post_ts_raw}); re-run preflight")
            elif age_hours > max_age_hours:
                errors.append(f"Baseline file is stale ({age_hours:.1f}h > {max_age_hours:.1f}h); re-run preflight right before switching")
        except ValueError:
            errors.append(f"Snapshot collected_at_utc is invalid: base={ts_raw} post={post_ts_raw}")
    pdb, bdb = post["db"], base["db"]
    if pdb["migrations_count"] < bdb["migrations_count"]:
        errors.append(f"migrations_count regressed: {bdb['migrations_count']} -> {pdb['migrations_count']}")
    elif pdb["migrations_count"] == bdb["migrations_count"] and pdb.get("migrations_fingerprint") != bdb.get("migrations_fingerprint"):
        errors.append("migrations_fingerprint changed with the same migration count (checksum or filename drift)")

    bmap, pmap = bdb.get("migrations_map"), pdb.get("migrations_map")
    if isinstance(bmap, dict) and isinstance(pmap, dict):
        for fname, bsum in bmap.items():
            if fname not in pmap:
                errors.append(f"Historical migration missing after switch: {fname}")
            elif pmap[fname] != bsum:
                errors.append(f"Historical migration checksum drifted for {fname}: {bsum} -> {pmap[fname]}")
    elif pdb["migrations_count"] > bdb["migrations_count"]:
        errors.append("migrations_map missing from baseline/post snapshot; cannot verify historical migrations across upgrade")

    if post.get("image") == base.get("image"):
        errors.append("Router image is unchanged from the baseline; the switch did not happen")
    for k in ("active_users", "active_accounts", "active_groups", "active_api_keys", "payment_orders"):
        if pdb[k] < bdb[k]:
            errors.append(f"DB {k} decreased: {bdb[k]} -> {pdb[k]}")

    try:
        b_bal = decimal.Decimal(str(bdb["total_balance"]))
        p_bal = decimal.Decimal(str(pdb["total_balance"]))
        if p_bal < 0:
            errors.append(f"DB total_balance became negative: {p_bal}")
        elif b_bal > 0 and p_bal == 0:
            errors.append(f"DB total_balance dropped to zero from {b_bal}")
    except (decimal.InvalidOperation, KeyError) as exc:
        errors.append(f"Invalid total_balance value: {exc}")

    print(f"[INFO] Baseline diff: migrations {bdb['migrations_count']} -> {pdb['migrations_count']}, "
          f"users {bdb['active_users']} -> {pdb['active_users']}, "
          f"balance {bdb['total_balance']} -> {pdb['total_balance']}, "
          f"orders {bdb['payment_orders']} -> {pdb['payment_orders']}")
else:
    errors.append(f"Baseline file not found at {base_path}; run preflight before switching")

if errors:
    for e in errors:
        print(f"[FAIL] {e}", file=sys.stderr)
    sys.exit(1)
print("[PASS] Container health (running=true, restarts=0, oom_killed=false) & DB baseline checks passed")
PY

echo "[4] Checking Router recent logs for fatal/panic/migration errors ..."
if ! ERR_COUNT=$(ssh "$SSH_HOST" 'sudo -n bash -s' <<'REMOTE_LOG_EOF'
set -euo pipefail
tmp_log="$(mktemp)"
trap 'rm -f "$tmp_log"' EXIT
if ! docker logs --since 15m nanafox-router-formal-router >"$tmp_log" 2>&1; then
  exit 1
fi
grep -ciE '"level"\s*:\s*"(fatal|panic)"|\bpanic:|checksum mismatch|migration failed' "$tmp_log" || true
REMOTE_LOG_EOF
); then
  echo "[FAIL] Failed to fetch/scan Router logs from $SSH_HOST (log content redacted)" >&2
  exit 1
fi
if [[ ! "$ERR_COUNT" =~ ^[0-9]+$ ]]; then
  echo "[FAIL] Unexpected error count output from remote log check: $ERR_COUNT" >&2
  exit 1
fi
echo "Fatal/panic/migration error lines in last 15m: $ERR_COUNT"
if [[ "$ERR_COUNT" != "0" ]]; then
  echo "[FAIL] Non-zero error lines in Router logs" >&2
  exit 1
fi
echo "[PASS] 0 fatal/panic/migration error lines in last 15m"

echo "[5] Checking public HTTP endpoints ..."
check_http() {
  local url="$1" expected="$2" method="${3:-GET}"
  local code
  code=$(curl -s --max-time 15 -X "$method" -o /dev/null -w '%{http_code}' "$url")
  if [[ "$code" == "$expected" ]]; then
    echo "[PASS] $method $url -> $code"
  else
    echo "[FAIL] $method $url -> $code (expected $expected)" >&2
    exit 1
  fi
}
check_http "${ROUTER_URL}/health" "200"
check_http "${ROUTER_URL}/" "200"
check_http "${ROUTER_URL}/v1/models" "401"
check_http "${ROUTER_URL}/internal/v1/studio-auth/login" "401" "POST"
check_http "${STUDIO_URL}/health" "200"

if (( SKIP_JS_CHECK == 0 )); then
  echo "[6] Verifying served entry JS matches local build ($LOCAL_DIST) ..."
  LOCAL_INDEX="$LOCAL_DIST/index.html"
  if [[ ! -f "$LOCAL_INDEX" ]]; then
    echo "[FAIL] Local built index.html not found at $LOCAL_INDEX (build frontend first or pass --local-dist / --skip-js-check)" >&2
    exit 1
  fi
  LOCAL_ENTRY=$(python3 -c 'import re,sys; m=re.search(r"src=\"(/assets/index-[^\"]+\.js)\"", open(sys.argv[1]).read()); print(m.group(1) if m else "")' "$LOCAL_INDEX")
  LIVE_ENTRY=$(curl -fsS --max-time 15 "${ROUTER_URL}/" | python3 -c 'import re,sys; m=re.search(r"src=\"(/assets/index-[^\"]+\.js)\"", sys.stdin.read()); print(m.group(1) if m else "")')
  if [[ -z "$LOCAL_ENTRY" || "$LOCAL_ENTRY" != "$LIVE_ENTRY" ]]; then
    echo "[FAIL] Entry JS mismatch: local='$LOCAL_ENTRY' live='$LIVE_ENTRY'" >&2
    exit 1
  fi
  LOCAL_SHA=$(shasum -a 256 "${LOCAL_DIST}${LOCAL_ENTRY}" | awk '{print $1}')
  REMOTE_SHA=$(curl -fsS --max-time 15 "${ROUTER_URL}${LIVE_ENTRY}" | shasum -a 256 | awk '{print $1}')
  if [[ "$LOCAL_SHA" == "$REMOTE_SHA" ]]; then
    echo "[PASS] Served ${LIVE_ENTRY} SHA256 matches local build (${LOCAL_SHA:0:12}...)"
  else
    echo "[FAIL] Served ${LIVE_ENTRY} SHA256 mismatch: local=$LOCAL_SHA remote=$REMOTE_SHA" >&2
    exit 1
  fi
fi

echo "=== Post-Switch Verification PASSED ==="
