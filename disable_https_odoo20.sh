#!/usr/bin/env bash
#=============================================================================
# disable_https_odoo20.sh - removes HTTPS added by enable_https_odoo20.sh
#
# Removes (if they exist):
#   * docker-compose.override.yml   (only if created by enable_https_odoo20.sh)
#   * nginx-ssl.conf
#   * certs/            (self-signed or copied Let's Encrypt certificate + key)
#   * letsencrypt/, renew_cert.sh, /etc/cron.d/odoo20-cert-renew
#   * ufw rule for the HTTPS port
# Then:
#   * recreates nginx with the installer's plain-HTTP nginx.conf
#   * changes Odoo's web.base.url from https://... to http://...
#   * makes sure proxy_mode = True stays in odoo.conf
# Safe to re-run.
#
# Usage:   sudo bash disable_https_odoo20.sh
# Options: BASE_DIR=/opt/odoo20-docker  HTTPS_PORT=443  DB_NAME=  KEEP_CERTS=1
#=============================================================================
set -Eeuo pipefail
trap 'echo -e "\033[0;31m[x]\033[0m Failed at line $LINENO" >&2' ERR

BASE_DIR="${BASE_DIR:-/opt/odoo20-docker}"
HTTPS_PORT="${HTTPS_PORT:-443}"
DB_NAME="${DB_NAME:-}"
KEEP_CERTS="${KEEP_CERTS:-0}"
MARK="# managed-by: enable_https_odoo20.sh"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
die()  { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"
[[ -d "${BASE_DIR}" ]] || die "Project folder not found: ${BASE_DIR}"
cd "${BASE_DIR}"
[[ -f docker-compose.yml && -f .env ]] || die "docker-compose.yml / .env missing in ${BASE_DIR}"
DC="docker compose"

CONF_FILE="$(sed -nE 's/^ODOO_CONF_FILE=//p' .env | head -1)"; CONF_FILE="${CONF_FILE:-odoo.conf}"
HTTP_PORT="$(sed -nE 's/^HTTP_PORT=//p' .env | head -1)";      HTTP_PORT="${HTTP_PORT:-80}"
if [[ -z "${DB_NAME}" && -f "${CONF_FILE}" ]]; then
    DB_NAME="$(sed -nE 's/^db_name *= *//p' "${CONF_FILE}" | head -1 | tr -d '[:space:]')"
fi

# detect the HTTPS port that was actually used (from the override file)
if [[ -f docker-compose.override.yml ]]; then
    P="$(sed -nE 's/^[[:space:]]*-[[:space:]]*"?([0-9]+):443"?.*/\1/p' docker-compose.override.yml | head -1)"
    [[ -n "${P}" ]] && HTTPS_PORT="${P}"
fi

#--- 1. Remove compose override ---------------------------------------------
if [[ -f docker-compose.override.yml ]]; then
    if grep -qF "${MARK}" docker-compose.override.yml; then
        cp -a docker-compose.override.yml "docker-compose.override.yml.bak.$(date +%s)"
        rm -f docker-compose.override.yml
        log "Removed docker-compose.override.yml (backup kept as .bak.*)"
    elif grep -qE 'nginx-ssl\.conf|/etc/nginx/certs|:443' docker-compose.override.yml; then
        warn "docker-compose.override.yml is hand-edited and contains HTTPS settings."
        warn "Remove the nginx 'ports: 443', 'nginx-ssl.conf' and 'certs' lines yourself, then re-run."
    else
        log "docker-compose.override.yml has no HTTPS settings - left alone."
    fi
else
    log "No docker-compose.override.yml - nothing to remove."
fi

#--- 2. Remove nginx HTTPS config and certificates ----------------------------
rm -f nginx-ssl.conf && log "Removed nginx-ssl.conf (if it existed)"

if [[ "${KEEP_CERTS}" == "1" ]]; then
    log "KEEP_CERTS=1 -> certificates left in place."
else
    if [[ -d certs ]]; then rm -rf certs && log "Removed certs/ (self-signed / HTTPS certificate and key)"; fi
    if [[ -d letsencrypt ]]; then rm -rf letsencrypt && log "Removed letsencrypt/"; fi
    rm -f renew_cert.sh
    if [[ -f /etc/cron.d/odoo20-cert-renew ]]; then
        rm -f /etc/cron.d/odoo20-cert-renew && log "Removed certificate renewal cron job"
    fi
fi

#--- 2b. Nginx level: strip every HTTPS bit ----------------------------------
# (a) docker-compose.yml: no 443 port, no cert/letsencrypt mounts, no nginx-ssl.conf
if grep -qE '(^|[^0-9])443:443|/etc/nginx/certs|/etc/letsencrypt|nginx-ssl\.conf' docker-compose.yml; then
    cp -a docker-compose.yml "docker-compose.yml.bak.$(date +%s)"
    sed -i -E '/^[[:space:]]*-[[:space:]]*"?[0-9.]*:?[0-9]*:?443:443"?[[:space:]]*$/d;
               /\/etc\/nginx\/certs/d; /\/etc\/letsencrypt/d; /nginx-ssl\.conf/d' docker-compose.yml
    log "Cleaned HTTPS port/volume lines from docker-compose.yml (backup kept)"
fi

# (b) the nginx site config actually mounted as conf.d/default.conf
NGINX_CONF="$(sed -nE 's#^[[:space:]]*-[[:space:]]*"?\.?/?([^:"[:space:]]+\.conf):/etc/nginx/conf\.d/default\.conf.*#\1#p' docker-compose.yml | head -1)"
NGINX_CONF="${NGINX_CONF:-nginx.conf}"
if [[ -f "${NGINX_CONF}" ]] && grep -qE 'listen[[:space:]]+(\[::\]:)?443|ssl_certificate|ssl_protocols|return[[:space:]]+30[12][[:space:]]+https' "${NGINX_CONF}"; then
    cp -a "${NGINX_CONF}" "${NGINX_CONF}.bak.$(date +%s)"
    log "${NGINX_CONF} contains HTTPS settings -> rewriting it as plain HTTP (backup kept)"
    cat > "${NGINX_CONF}" <<'NGINXCONF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream odoo_backend   { server odoo:8069; }
upstream odoo_websocket { server odoo:8072; }

server {
    listen 80;
    server_name _;

    client_max_body_size 200m;
    proxy_read_timeout    720s;
    proxy_connect_timeout 720s;
    proxy_send_timeout    720s;

    proxy_set_header Host              $http_host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Host  $host;

    location /websocket {
        proxy_pass http://odoo_websocket;
        proxy_http_version 1.1;
        proxy_set_header Upgrade    $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host       $http_host;
        proxy_read_timeout 3600s;
    }

    location / {
        proxy_pass http://odoo_backend;
        proxy_redirect off;
    }

    location ~* /web/static/ {
        proxy_buffering on;
        expires 10d;
        proxy_pass http://odoo_backend;
    }

    gzip on;
    gzip_min_length 1100;
    gzip_types text/css text/plain text/xml application/xml application/json
               application/javascript image/jpeg image/png;
    gzip_vary on;
}
NGINXCONF
else
    log "${NGINX_CONF} has no HTTPS settings."
fi

#--- 3. Firewall -------------------------------------------------------------
if [[ "${HTTPS_PORT}" != "${HTTP_PORT}" && "${HTTPS_PORT}" != "80" ]] \
   && command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
    ufw delete allow "${HTTPS_PORT}/tcp" >/dev/null 2>&1 && log "ufw: closed ${HTTPS_PORT}/tcp" || true
fi

#--- 4. proxy_mode (needed behind nginx, works for http too) -----------------
if [[ -f "${CONF_FILE}" ]]; then
    if ! grep -Eq '^[[:space:]]*proxy_mode[[:space:]]*=[[:space:]]*(True|true|1)' "${CONF_FILE}"; then
        cp -a "${CONF_FILE}" "${CONF_FILE}.bak.$(date +%s)"
        sed -i '/^[[:space:]]*proxy_mode[[:space:]]*=/d' "${CONF_FILE}"
        printf '\nproxy_mode = True\n' >> "${CONF_FILE}"
        log "Enabled proxy_mode in ${CONF_FILE}"
    fi
fi

#--- 5. Recreate nginx with plain HTTP ---------------------------------------
log "Recreating nginx (HTTP only)..."
$DC up -d --force-recreate nginx
sleep 3
$DC exec -T nginx nginx -t >/dev/null 2>&1 || {
    $DC logs --tail 40 nginx >&2 || true
    die "Nginx config test failed - the installer's nginx.conf may contain HTTPS settings. See output above."
}

ok=0
for _ in $(seq 1 40); do
    if curl -sf -o /dev/null "http://127.0.0.1:${HTTP_PORT}/web/login"; then ok=1; break; fi
    sleep 3
done
if [[ ${ok} -ne 1 ]]; then
    $DC ps || true
    $DC logs --tail 50 odoo nginx || true
    die "HTTP did not answer on port ${HTTP_PORT}."
fi
log "HTTP is working on port ${HTTP_PORT}."

# confirm nothing HTTPS is left in the running nginx
LEFT="$($DC exec -T nginx nginx -T 2>/dev/null | grep -E 'listen[[:space:]]+.*443|ssl_certificate|return[[:space:]]+30[12][[:space:]]+https' || true)"
if [[ -n "${LEFT}" ]]; then
    warn "nginx still has HTTPS directives:"; echo "${LEFT}" >&2
else
    log "nginx check: no 443 / ssl / https-redirect directives left."
fi
if $DC port nginx 443 2>/dev/null | grep -q ':'; then warn "nginx still publishes port 443"; else log "nginx publishes no HTTPS port."; fi

#--- 6. Odoo base URL -> http -------------------------------------------------
if [[ -n "${DB_NAME}" ]]; then
    [[ "${DB_NAME}" =~ ^[A-Za-z0-9_]+$ ]] || die "Invalid DB_NAME: ${DB_NAME}"
    log "Switching web.base.url from https to http..."
    OUT="$(cat <<'PYEOF' | $DC run --rm -T -e ODOO_HTTP_PORT="${HTTP_PORT}" odoo shell -c "/etc/odoo/${CONF_FILE}" -d "${DB_NAME}" --workers=0 2>&1 || true
import os
from urllib.parse import urlsplit
icp = env['ir.config_parameter'].sudo()
cur = icp.get_param('web.base.url') or ''
if cur.startswith('https://'):
    host = urlsplit(cur).hostname
    port = os.environ['ODOO_HTTP_PORT']
    new = 'http://' + host + ('' if port == '80' else ':' + port)
    icp.set_param('web.base.url', new)
    print('BASEURL_CHANGED ' + new)
else:
    print('BASEURL_UNCHANGED ' + cur)
icp.set_param('web.base.url.freeze', 'True')
env.cr.commit()
PYEOF
)"
    LINE="$(grep -E 'BASEURL_(CHANGED|UNCHANGED)' <<<"${OUT}" | head -1 || true)"
    if [[ -n "${LINE}" ]]; then log "${LINE}"
    else warn "Could not update web.base.url automatically (Settings > Technical > System Parameters)."; fi
else
    warn "No db_name found; set web.base.url to http://... manually."
fi

[[ -f credentials.txt ]] && sed -i -E 's|^(Odoo URL +: )https://|\1http://|' credentials.txt || true

echo
echo "=============================================================="
echo "  HTTPS removed. Odoo now runs on plain HTTP, port ${HTTP_PORT}."
echo "  Test : curl -I http://127.0.0.1:${HTTP_PORT}/web/login"
echo "  Browsers that cached the old https:// address: open the http:// URL"
echo "  directly (clear HSTS/redirect cache if the browser forces https)."
echo "  Do NOT re-run enable_https_odoo20.sh unless you want HTTPS again."
echo "=============================================================="
