#!/usr/bin/env bash
#=============================================================================
# enable_https_odoo20.sh - HTTPS for the Odoo 20 Docker install using a real
#                          domain name and a free Let's Encrypt certificate.
#
# What it does:
#   1. checks the domain points to this server and port 80 is usable
#   2. creates docker-compose.override.yml  (publishes 443, mounts config+certs)
#   3. starts nginx with an HTTP config that serves the ACME challenge
#   4. gets the certificate with certbot (docker, webroot method)
#   5. writes nginx-ssl.conf (HTTP->HTTPS redirect + TLS) and recreates nginx
#   6. opens ufw ports, keeps proxy_mode = True in odoo.conf
#   7. sets Odoo web.base.url to https://DOMAIN
#   8. installs automatic renewal (renew_cert.sh + /etc/cron.d/odoo20-cert-renew)
#
# Undo with:  sudo bash disable_https_odoo20.sh
# Safe to re-run.
#
# Usage:
#   sudo bash enable_https_odoo20.sh erp.example.com admin@example.com
#   or set DOMAIN='' and EMAIL='' near the top of this file, then:
#   sudo bash enable_https_odoo20.sh
#
# Options (env): BASE_DIR=/opt/odoo20-docker  HTTPS_PORT=443  DB_NAME=
#                STAGING=1   (use Let's Encrypt test server; cert NOT trusted,
#                             good for testing without hitting rate limits)
#
# Requirements: DNS A record of DOMAIN -> this server's public IP, and
#               port 80 (and the HTTPS port) reachable from the internet.
#=============================================================================
set -Eeuo pipefail
trap 'echo -e "\033[0;31m[x]\033[0m Failed at line $LINENO" >&2' ERR

#--- EDIT HERE: set your domain and email (or pass them as arguments) --------
DOMAIN='almarouf.linovatesolutions.com'        # e.g. DOMAIN='erp.example.com'
EMAIL='neerajkrishnan82@gmail.com'         # e.g. EMAIL='admin@example.com'
#------------------------------------------------------------------------------
DOMAIN="${1:-${DOMAIN}}"     # command-line argument wins over the value above
EMAIL="${2:-${EMAIL}}"
BASE_DIR="${BASE_DIR:-/opt/odoo20-docker}"
HTTPS_PORT="${HTTPS_PORT:-443}"
DB_NAME="${DB_NAME:-}"
STAGING="${STAGING:-0}"
MARK="# managed-by: enable_https_odoo20.sh"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
die()  { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

#--- 0. Checks ---------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0 DOMAIN EMAIL"
[[ -n "${DOMAIN}" && -n "${EMAIL}" ]] || die "Usage: sudo bash $0 erp.example.com admin@example.com"
[[ "${DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "${DOMAIN}" == *.* ]] \
    || die "Invalid domain: ${DOMAIN} (use a real domain name, not an IP)"
[[ "${EMAIL}" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Invalid email: ${EMAIL}"
[[ "${HTTPS_PORT}" =~ ^[0-9]+$ ]] || die "Invalid HTTPS_PORT: ${HTTPS_PORT}"
[[ -d "${BASE_DIR}" ]] || die "Project folder not found: ${BASE_DIR}"
cd "${BASE_DIR}"
[[ -f docker-compose.yml && -f .env ]] || die "docker-compose.yml / .env missing in ${BASE_DIR}"
command -v docker &>/dev/null || die "docker not found"
DC="docker compose"

CONF_FILE="$(sed -nE 's/^ODOO_CONF_FILE=//p' .env | head -1)"; CONF_FILE="${CONF_FILE:-odoo.conf}"
HTTP_PORT="$(sed -nE 's/^HTTP_PORT=//p' .env | head -1)";      HTTP_PORT="${HTTP_PORT:-80}"
if [[ -z "${DB_NAME}" && -f "${CONF_FILE}" ]]; then
    DB_NAME="$(sed -nE 's/^db_name *= *//p' "${CONF_FILE}" | head -1 | tr -d '[:space:]')"
fi

[[ "${HTTP_PORT}" == "80" ]] || die "HTTP_PORT is ${HTTP_PORT}. Let's Encrypt validates on port 80 only - set HTTP_PORT=80 in .env and run '$DC up -d' first."
[[ "${HTTPS_PORT}" != "80" ]] || die "HTTPS_PORT cannot be 80."

# nginx port 443 must be free (unless it's our own nginx from a previous run)
if ss -ltnH "sport = :${HTTPS_PORT}" 2>/dev/null | grep -q . \
   && ! $DC port nginx 443 2>/dev/null | grep -q ':'; then
    die "Port ${HTTPS_PORT} is already used by another program (check: ss -ltnp | grep :${HTTPS_PORT})."
fi

# existing override that we did not create -> do not touch
if [[ -f docker-compose.override.yml ]] && ! grep -qF "${MARK}" docker-compose.override.yml; then
    die "docker-compose.override.yml exists and was not created by this script. Merge manually or move it away."
fi

# DNS check
RESOLVED="$(getent ahostsv4 "${DOMAIN}" 2>/dev/null | awk '{print $1; exit}' || true)"
[[ -n "${RESOLVED}" ]] || die "${DOMAIN} does not resolve. Create a DNS A record pointing to this server first."
PUBIP="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
if [[ -n "${PUBIP}" && "${RESOLVED}" != "${PUBIP}" ]]; then
    warn "${DOMAIN} resolves to ${RESOLVED} but this server's public IP looks like ${PUBIP}."
    warn "Let's Encrypt will fail if DNS does not point here (behind NAT/Cloudflare proxy? turn the proxy off for issuing)."
fi

STAGING_FLAG=""; CURL_K=""
if [[ "${STAGING}" == "1" ]]; then
    STAGING_FLAG="--staging"; CURL_K="-k"
    warn "STAGING=1: test certificate, browsers will NOT trust it. Re-run without STAGING for the real one."
fi

PORT_SFX=""; [[ "${HTTPS_PORT}" == "443" ]] || PORT_SFX=":${HTTPS_PORT}"

mkdir -p letsencrypt/www

#--- helpers -----------------------------------------------------------------
certbot_run() {
    docker run --rm \
        -v "${BASE_DIR}/letsencrypt:/etc/letsencrypt" \
        -v "${BASE_DIR}/letsencrypt/www:/var/www/certbot" \
        certbot/certbot "$@"
}

nginx_apply() {
    $DC up -d --force-recreate nginx
    sleep 3
    $DC exec -T nginx nginx -t >/dev/null 2>&1 || {
        $DC logs --tail 40 nginx >&2 || true
        die "Nginx config test failed - see output above."
    }
}

#--- 1. Compose override -------------------------------------------------------
if [[ -f docker-compose.override.yml ]]; then
    cp -a docker-compose.override.yml "docker-compose.override.yml.bak.$(date +%s)"
fi
cat > docker-compose.override.yml <<EOF
${MARK}
services:
  nginx:
    ports:
      - "${HTTPS_PORT}:443"
    volumes:
      - ./nginx-ssl.conf:/etc/nginx/conf.d/default.conf:ro
      - ./letsencrypt:/etc/letsencrypt:ro
      - ./letsencrypt/www:/var/www/certbot:ro
EOF
log "Wrote docker-compose.override.yml"

#--- 2. Temporary HTTP config that serves the ACME challenge -------------------
cat > nginx-ssl.conf <<'NGINXCONF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream odoo_backend   { server odoo:8069; }
upstream odoo_websocket { server odoo:8072; }

server {
    listen 80;
    server_name _;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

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
}
NGINXCONF
log "Starting nginx with the ACME challenge location..."
nginx_apply

#--- 3. Get the certificate -----------------------------------------------------
log "Requesting Let's Encrypt certificate for ${DOMAIN}..."
if ! certbot_run certonly --webroot -w /var/www/certbot -d "${DOMAIN}" \
        --email "${EMAIL}" --agree-tos --no-eff-email --non-interactive \
        --keep-until-expiring ${STAGING_FLAG}; then
    warn "Certificate request failed. Odoo is still reachable over plain HTTP."
    warn "Checklist:"
    warn "  - DNS A record of ${DOMAIN} -> ${PUBIP:-the server public IP}"
    warn "  - port 80 open in the cloud firewall / security group / router"
    warn "  - no Cloudflare proxy (orange cloud) while issuing"
    warn "  - Let's Encrypt rate limits (try STAGING=1 to test)"
    die "Could not obtain certificate."
fi
[[ -f "letsencrypt/live/${DOMAIN}/fullchain.pem" ]] || die "Certificate files not found in letsencrypt/live/${DOMAIN}/"
log "Certificate obtained."

#--- 4. Final HTTPS nginx config -------------------------------------------------
cat > nginx-ssl.conf <<'NGINXCONF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream odoo_backend   { server odoo:8069; }
upstream odoo_websocket { server odoo:8072; }

# HTTP: ACME challenge + redirect to HTTPS
server {
    listen 80;
    server_name __DOMAIN__;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 301 https://$host__PORTSFX__$request_uri;
    }
}

# HTTP requests for any other host name / IP: also go to the domain
server {
    listen 80 default_server;
    server_name _;
    return 301 https://__DOMAIN____PORTSFX__$request_uri;
}

server {
    listen 443 ssl http2;
    server_name __DOMAIN__;

    ssl_certificate     /etc/letsencrypt/live/__DOMAIN__/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/__DOMAIN__/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_prefer_server_ciphers off;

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
sed -i -e "s|__DOMAIN__|${DOMAIN}|g" -e "s|__PORTSFX__|${PORT_SFX}|g" nginx-ssl.conf
log "Wrote nginx-ssl.conf"

#--- 5. Firewall -------------------------------------------------------------
if command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 && log "ufw: opened 80/tcp" || true
    ufw allow "${HTTPS_PORT}/tcp" >/dev/null 2>&1 && log "ufw: opened ${HTTPS_PORT}/tcp" || true
fi

#--- 6. proxy_mode -------------------------------------------------------------
ODOO_RESTART=0
if [[ -f "${CONF_FILE}" ]]; then
    if ! grep -Eq '^[[:space:]]*proxy_mode[[:space:]]*=[[:space:]]*(True|true|1)' "${CONF_FILE}"; then
        cp -a "${CONF_FILE}" "${CONF_FILE}.bak.$(date +%s)"
        sed -i '/^[[:space:]]*proxy_mode[[:space:]]*=/d' "${CONF_FILE}"
        printf '\nproxy_mode = True\n' >> "${CONF_FILE}"
        log "Enabled proxy_mode in ${CONF_FILE}"
        ODOO_RESTART=1
    fi
fi
if [[ ${ODOO_RESTART} -eq 1 ]]; then
    log "Restarting odoo (proxy_mode changed)..."
    $DC restart odoo
fi

#--- 7. Apply and test -------------------------------------------------------------
log "Recreating nginx with HTTPS..."
nginx_apply

ok=0
for _ in $(seq 1 40); do
    if curl -sf ${CURL_K} -o /dev/null --resolve "${DOMAIN}:${HTTPS_PORT}:127.0.0.1" \
         "https://${DOMAIN}:${HTTPS_PORT}/web/login"; then ok=1; break; fi
    sleep 3
done
if [[ ${ok} -ne 1 ]]; then
    $DC ps || true
    $DC logs --tail 50 odoo nginx || true
    die "HTTPS did not answer on port ${HTTPS_PORT}. Run: sudo bash disable_https_odoo20.sh  to go back to HTTP."
fi
log "HTTPS is working: https://${DOMAIN}${PORT_SFX}/"

#--- 8. Odoo base URL -> https ---------------------------------------------------------
if [[ -n "${DB_NAME}" ]]; then
    [[ "${DB_NAME}" =~ ^[A-Za-z0-9_]+$ ]] || die "Invalid DB_NAME: ${DB_NAME}"
    log "Setting web.base.url to https://${DOMAIN}${PORT_SFX} ..."
    OUT="$(cat <<'PYEOF' | $DC run --rm -T -e ODOO_DOMAIN="${DOMAIN}" -e ODOO_HTTPS_PORT="${HTTPS_PORT}" odoo shell -c "/etc/odoo/${CONF_FILE}" -d "${DB_NAME}" --workers=0 2>&1 || true
import os
icp = env['ir.config_parameter'].sudo()
domain = os.environ['ODOO_DOMAIN']
port = os.environ['ODOO_HTTPS_PORT']
new = 'https://' + domain + ('' if port == '443' else ':' + port)
icp.set_param('web.base.url', new)
icp.set_param('web.base.url.freeze', 'True')
env.cr.commit()
print('BASEURL_CHANGED ' + new)
PYEOF
)"
    LINE="$(grep -E 'BASEURL_CHANGED' <<<"${OUT}" | head -1 || true)"
    if [[ -n "${LINE}" ]]; then log "${LINE}"
    else warn "Could not update web.base.url automatically (Settings > Technical > System Parameters)."; fi
else
    warn "No db_name found; set web.base.url to https://${DOMAIN}${PORT_SFX} manually."
fi

SITE_URL="https://${DOMAIN}${PORT_SFX}"
if [[ -f credentials.txt ]] && grep -qE '^Odoo URL +: ' credentials.txt; then
    sed -i -E "s|^(Odoo URL +: ).*|\1${SITE_URL}|" credentials.txt
else
    printf 'Odoo URL     : %s\n' "${SITE_URL}" >> credentials.txt
fi
log "Domain URL saved in credentials.txt: ${SITE_URL}"

# remember the domain in .env (informational)
sed -i '/^ODOO_DOMAIN=/d' .env
printf 'ODOO_DOMAIN=%s\n' "${DOMAIN}" >> .env

#--- 9. Auto-renewal -------------------------------------------------------------------------
cat > renew_cert.sh <<EOF
#!/usr/bin/env bash
# managed-by: enable_https_odoo20.sh - renews the Let's Encrypt certificate
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cd "${BASE_DIR}" || exit 1
docker run --rm \\
    -v "${BASE_DIR}/letsencrypt:/etc/letsencrypt" \\
    -v "${BASE_DIR}/letsencrypt/www:/var/www/certbot" \\
    certbot/certbot renew --webroot -w /var/www/certbot --quiet ${STAGING_FLAG} || exit 1
docker compose exec -T nginx nginx -s reload
EOF
chmod 755 renew_cert.sh

cat > /etc/cron.d/odoo20-cert-renew <<EOF
${MARK}
# Runs daily; certbot only renews when the certificate has < 30 days left.
17 3 * * * root ${BASE_DIR}/renew_cert.sh >> /var/log/odoo20-cert-renew.log 2>&1
EOF
chmod 644 /etc/cron.d/odoo20-cert-renew
log "Auto-renewal installed (daily check, /var/log/odoo20-cert-renew.log)."

echo
echo "=============================================================="
echo "  HTTPS enabled for Odoo with Let's Encrypt."
echo "  URL     : https://${DOMAIN}${PORT_SFX}/"
echo "  HTTP    : port 80 redirects to HTTPS"
echo "  Renewal : automatic (test: sudo ${BASE_DIR}/renew_cert.sh)"
echo "  Undo    : sudo bash disable_https_odoo20.sh"
echo "=============================================================="
