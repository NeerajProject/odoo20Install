#!/usr/bin/env bash
# fix_report.sh - make images (logo etc.) show up in QWeb PDF reports.
#
# Why images vanish: wkhtmltopdf runs INSIDE the odoo container and downloads
# every image/CSS from `report.url` (or web.base.url if unset). When that is
# your public URL (https://erp.example.com, or localhost:80 behind nginx) the
# container can't reach it, so the PDF is rendered without images.
# Fix: point report.url at Odoo's own port inside the container.
#
# Usage (on the server):
#   sudo bash fix_report.sh
#   sudo DB=mydb bash fix_report.sh
#   sudo INTERNAL_URL=http://127.0.0.1:8069 bash fix_report.sh
#
# Optional env: BASE_DIR, DB, DB_USER, ODOO_SVC, DB_SVC, INTERNAL_URL, SKIP_RESTART=1

set -euo pipefail

BASE_DIR="${BASE_DIR:-/opt/odoo20-docker}"
ODOO_SVC="${ODOO_SVC:-odoo}"
SKIP_RESTART="${SKIP_RESTART:-0}"

log()  { printf '\033[1;34m[fix_report]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[fix_report] WARN:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[fix_report] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root (sudo bash fix_report.sh)"
[[ -d "$BASE_DIR" ]] || die "BASE_DIR $BASE_DIR not found"
cd "$BASE_DIR"
DC="docker compose"
$DC ps >/dev/null 2>&1 || die "docker compose not working in $BASE_DIR"

# ---------------------------------------------------------------- config
CONF="$(find "$BASE_DIR" -maxdepth 3 -name 'odoo.conf' -not -name '*.bak' 2>/dev/null | head -n1 || true)"
conf_get() { [[ -n "$CONF" ]] && sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | head -n1 | tr -d '\r' || true; }

DB_USER="${DB_USER:-$(conf_get db_user)}"; DB_USER="${DB_USER:-odoo}"
DB="${DB:-$(conf_get db_name)}"
[[ "$DB" == "False" ]] && DB=""
HTTP_PORT_IN="$(conf_get http_port)"; HTTP_PORT_IN="${HTTP_PORT_IN:-8069}"
INTERNAL_URL="${INTERNAL_URL:-http://127.0.0.1:${HTTP_PORT_IN}}"

DB_SVC="${DB_SVC:-$($DC config --services | grep -E '^(db|postgres|postgresql)$' | head -n1 || true)}"
[[ -n "$DB_SVC" ]] || die "could not find postgres service (set DB_SVC=...)"

psql_q() { $DC exec -T "$DB_SVC" psql -U "$DB_USER" -d "${2:-$DB}" -v ON_ERROR_STOP=1 -qAt -c "$1"; }

if [[ -z "$DB" ]]; then
  mapfile -t DBS < <($DC exec -T "$DB_SVC" psql -U "$DB_USER" -d postgres -qAt \
    -c "select datname from pg_database where not datistemplate and datname<>'postgres'" | tr -d '\r')
  [[ ${#DBS[@]} -eq 1 ]] || die "found databases: ${DBS[*]:-none}. Re-run with DB=<name>"
  DB="${DBS[0]}"
fi
log "database: $DB   odoo service: $ODOO_SVC   report url: $INTERNAL_URL"

# ---------------------------------------------------------------- 1. parameters
log "current parameters:"
psql_q "select key||' = '||value from ir_config_parameter where key in ('web.base.url','web.base.url.freeze','report.url')" || true

upsert() {
  psql_q "insert into ir_config_parameter (key,value,create_uid,write_uid,create_date,write_date)
          values ('$1','$2',1,1,now(),now())
          on conflict (key) do update set value=excluded.value, write_date=now()" >/dev/null
}
upsert "report.url" "$INTERNAL_URL"
upsert "web.base.url.freeze" "True"   # stop Odoo overwriting web.base.url on login
log "set report.url=$INTERNAL_URL and web.base.url.freeze=True"

# ---------------------------------------------------------------- 2. company logo
log "company logo check:"
psql_q "select c.id||' | '||c.name||' | logo: '||
        case when exists (select 1 from ir_attachment a
                          where a.res_model='res.partner' and a.res_field='image_1920' and a.res_id=c.partner_id)
             or p.image_1920 is not null
        then 'present' else 'MISSING' end
        from res_company c join res_partner p on p.id=c.partner_id" 2>/dev/null \
  || warn "could not query companies"
log "(if MISSING: Settings > General Settings > Companies > Update Info > upload logo)"

# ---------------------------------------------------------------- 3. stale assets
log "clearing cached web assets (forces regeneration)"
psql_q "delete from ir_attachment where url like '/web/assets/%'" >/dev/null || warn "asset cleanup failed"

# ---------------------------------------------------------------- 4. restart
if [[ "$SKIP_RESTART" != "1" ]]; then
  log "restarting $ODOO_SVC (clears config-parameter cache)"
  $DC restart "$ODOO_SVC" >/dev/null
  for i in $(seq 1 60); do
    if $DC exec -T "$ODOO_SVC" python3 - "$INTERNAL_URL/web/login" >/dev/null 2>&1 <<'PY'
import sys, urllib.request
urllib.request.urlopen(sys.argv[1], timeout=3)
PY
    then log "odoo is up"; break; fi
    sleep 3
    [[ $i -eq 60 ]] && die "odoo did not come back; check: $DC logs --tail 50 $ODOO_SVC"
  done
fi

# ---------------------------------------------------------------- 5. diagnostics
log "wkhtmltopdf:"
$DC exec -T "$ODOO_SVC" wkhtmltopdf --version 2>&1 | sed 's/^/    /' \
  || warn "wkhtmltopdf not found in container"
log "  (should say 'with patched qt'; unpatched builds drop headers/footers/images)"

log "fetching company logo from inside the container (what wkhtmltopdf does):"
$DC exec -T "$ODOO_SVC" python3 - "$INTERNAL_URL" "$DB" <<'PY' || warn "logo fetch failed - see message above"
import sys, urllib.request
base, db = sys.argv[1], sys.argv[2]
url = f"{base}/web/image/res.company/1/logo?db={db}"
try:
    r = urllib.request.urlopen(url, timeout=10)
    data = r.read()
    print(f"    {url} -> HTTP {r.status}, {r.headers.get('Content-Type')}, {len(data)} bytes")
except Exception as e:
    print(f"    {url} -> FAILED: {e}")
    sys.exit(1)
PY

cat <<EOF

Done. Now re-print the invoice (INV/2026/00003) and check the logo.
If images are still missing:
  * Multi-db setup: make sure only one db is served (db_name / dbfilter in odoo.conf).
  * Logo MISSING above: upload it on the company record.
  * Layout: Settings > General Settings > Business Documents > Configure Document Layout.
  * Logs: docker compose logs --tail 100 $ODOO_SVC | grep -i wkhtml
EOF
