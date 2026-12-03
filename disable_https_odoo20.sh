#!/usr/bin/env bash
# Disable HTTPS for the Odoo 20 Docker deployment created by
# enable_https_odoo20.sh. Restore HTTP-only access and remove its
# self-signed certificate (if present).
#
# Usage:
#   sudo bash disable_https_odoo20.sh
#   sudo BASE_DIR=/opt/odoo20-docker PUBLIC_IP=1.2.3.4 bash disable_https_odoo20.sh
#
# Optional:
#   BASE_DIR=/opt/odoo20-docker
#   PUBLIC_IP=                 # auto-detected if empty
#   DB_NAME=                   # otherwise read from odoo.conf

set -Eeuo pipefail
trap 'echo "[ERROR] Failed at line $LINENO" >&2' ERR

BASE_DIR="${BASE_DIR:-/opt/odoo20-docker}"
PUBLIC_IP="${PUBLIC_IP:-}"
DB_NAME="${DB_NAME:-}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
die()  { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"
[[ -d "$BASE_DIR" ]] || die "Project folder not found: $BASE_DIR"
cd "$BASE_DIR"
[[ -f docker-compose.yml && -f .env ]] || die "docker-compose.yml or .env is missing"

DC="docker compose"
CONF_FILE="$(sed -nE 's/^ODOO_CONF_FILE=//p' .env | head -1)"
CONF_FILE="${CONF_FILE:-odoo.conf}"
HTTP_PORT="$(sed -nE 's/^HTTP_PORT=//p' .env | head -1)"
HTTP_PORT="${HTTP_PORT:-80}"
[[ -f "$CONF_FILE" ]] || die "Odoo config not found: $CONF_FILE"
[[ "$HTTP_PORT" =~ ^[0-9]+$ ]] || die "HTTP_PORT must be numeric"

# Determine the address used for the HTTP URL.
if [[ ! "$PUBLIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    # Use the server's primary local interface address; no external HTTPS lookup.
    PUBLIC_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
[[ -n "$PUBLIC_IP" ]] || die "Could not determine server IP; rerun with PUBLIC_IP=<server-ip>"

PORT_SUFFIX=""
[[ "$HTTP_PORT" != "80" ]] && PORT_SUFFIX=":${HTTP_PORT}"
HTTP_URL="http://${PUBLIC_IP}${PORT_SUFFIX}"

# Remove only the HTTPS override created by the companion script.
MARK="# managed-by: enable_https_odoo20.sh"
if [[ -f docker-compose.override.yml ]]; then
    if grep -qF "$MARK" docker-compose.override.yml; then
        rm -f docker-compose.override.yml
        log "Removed HTTPS docker-compose override."
    else
        warn "docker-compose.override.yml is not marked as managed by enable_https_odoo20.sh; leaving it untouched."
        warn "Remove its HTTPS nginx port/volume entries manually if it contains them."
    fi
fi

# Remove the HTTPS nginx configuration written by the companion script.
if [[ -f nginx-ssl.conf ]] && grep -qF 'ssl_certificate' nginx-ssl.conf; then
    rm -f nginx-ssl.conf
    log "Removed nginx-ssl.conf."
fi

# Remove the self-signed certificate only when it is actually self-signed.
if [[ -f certs/fullchain.pem ]]; then
    CERT_SUBJECT="$(openssl x509 -in certs/fullchain.pem -noout -subject 2>/dev/null || true)"
    CERT_ISSUER="$(openssl x509 -in certs/fullchain.pem -noout -issuer 2>/dev/null || true)"
    if [[ -n "$CERT_SUBJECT" && "$CERT_SUBJECT" == "${CERT_ISSUER/issuer=/subject=}" ]]; then
        rm -f certs/fullchain.pem certs/privkey.pem
        rmdir certs 2>/dev/null || true
        log "Removed the self-signed certificate and private key."
    else
        warn "certs/fullchain.pem does not appear to be self-signed; certificate files were preserved."
    fi
fi

# Remove renewal artifacts created by the HTTPS script, if present.
if [[ -f /etc/cron.d/odoo20-cert-renew ]] &&
   grep -qF "$BASE_DIR/renew_cert.sh" /etc/cron.d/odoo20-cert-renew; then
    rm -f /etc/cron.d/odoo20-cert-renew
    log "Removed HTTPS certificate renewal cron job."
fi
if [[ -f renew_cert.sh ]] && grep -qF 'certbot renew' renew_cert.sh; then
    rm -f renew_cert.sh
    log "Removed HTTPS renewal script."
fi

# Update Odoo's canonical URL to HTTP.
if [[ -z "$DB_NAME" ]]; then
    DB_NAME="$(sed -nE 's/^db_name *= *//p' "$CONF_FILE" | head -1 | tr -d '[:space:]')"
fi

if [[ -n "$DB_NAME" ]]; then
    [[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "Invalid DB_NAME: $DB_NAME"
    log "Setting Odoo web.base.url to $HTTP_URL"
    OUT="$(
        printf '%s\n' \
          'import os' \
          'icp = env["ir.config_parameter"].sudo()' \
          'icp.set_param("web.base.url", os.environ["ODOO_HTTP_URL"])' \
          'icp.set_param("web.base.url.freeze", "True")' \
          'env.cr.commit()' \
          'print("HTTP_BASE_URL_UPDATED")' |
        $DC run --rm -T -e ODOO_HTTP_URL="$HTTP_URL" odoo \
          shell -c "/etc/odoo/$CONF_FILE" -d "$DB_NAME" --workers=0 2>&1
    )" || {
        echo "$OUT" >&2
        die "Could not update web.base.url. Set it manually in Settings > Technical > System Parameters."
    }
    grep -q 'HTTP_BASE_URL_UPDATED' <<<"$OUT" || {
        echo "$OUT" >&2
        die "Odoo did not confirm the HTTP base URL update."
    }
    log "Odoo web.base.url updated."
else
    warn "No db_name found in $CONF_FILE; set web.base.url manually to $HTTP_URL."
fi

# Keep credentials.txt consistent, if the installer created it.
if [[ -f credentials.txt ]]; then
    sed -i "s|^Odoo URL[[:space:]]*:.*|Odoo URL        : $HTTP_URL|" credentials.txt
fi

# Recreate nginx without the HTTPS override. The installer's original
# nginx.conf / port mapping is used again.
log "Recreating nginx with the installer's original HTTP configuration..."
$DC up -d --force-recreate nginx

echo
echo "=============================================================="
echo " HTTP URL : $HTTP_URL"
echo " HTTPS    : disabled by this script"
echo "=============================================================="
echo "If HTTP does not respond, check the installer's nginx.conf and:"
echo "  cd $BASE_DIR && docker compose ps"
echo "  cd $BASE_DIR && docker compose logs --tail=80 nginx"
echo
