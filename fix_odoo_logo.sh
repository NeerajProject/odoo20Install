#!/usr/bin/env bash
#=============================================================================
# fix_odoo_logo.sh - fixes missing logo/header/footer in Odoo PDF reports
#  * installs patched-Qt wkhtmltopdf in the Docker image
#  * sets report.url so wkhtmltopdf can load images inside the container
#  * prints company data so you can check name / logo / address
#
# Usage:  sudo bash fix_odoo_logo.sh
# Options: BASE_DIR=/opt/odoo20-docker   DB_NAME=odoo
#=============================================================================
set -Eeuo pipefail
trap 'echo "[x] Failed at line $LINENO" >&2' ERR

BASE_DIR="${BASE_DIR:-/opt/odoo20-docker}"
DB_NAME="${DB_NAME:-odoo}"
WK_VERSION="0.12.6.1-3"

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0" >&2; exit 1; }
cd "${BASE_DIR}"

{
echo "[+] 1. Patching Dockerfile (skipped if already done)"
if ! grep -q wkhtmltox Dockerfile; then
    cp -a Dockerfile Dockerfile.bak
    sed -i '/apt-get install -y --no-install-recommends wkhtmltopdf/d' Dockerfile
    cat > /tmp/wk.snip <<'EOF'
RUN ARCH=$(dpkg --print-architecture) && apt-get update \
 && curl -fsSL -o /tmp/wk.deb "https://github.com/wkhtmltopdf/packaging/releases/download/WK_VERSION_PLACEHOLDER/wkhtmltox_WK_VERSION_PLACEHOLDER.bookworm_${ARCH}.deb" \
 && apt-get install -y --no-install-recommends /tmp/wk.deb xfonts-75dpi xfonts-base \
 && rm -f /tmp/wk.deb && rm -rf /var/lib/apt/lists/*

EOF
    sed -i "s/WK_VERSION_PLACEHOLDER/${WK_VERSION}/g" /tmp/wk.snip
    awk 'FNR==NR{s=s $0 "\n"; next} /^RUN useradd/{printf "%s", s} {print}' /tmp/wk.snip Dockerfile > Dockerfile.new
    mv Dockerfile.new Dockerfile
    echo "    patched (backup: Dockerfile.bak)"
else
    echo "    already patched"
fi

echo "[+] 2. Rebuilding image and starting containers"
docker compose build odoo
docker compose up -d

echo "[+] 3. Setting report.url and reading company data"
docker compose run --rm -T odoo shell -c /etc/odoo/odoo.conf -d "${DB_NAME}" --workers=0 2>/dev/null <<'EOF'
p = env['ir.config_parameter']
p.set_param('report.url', 'http://localhost:8069')
p.set_param('web.base.url.freeze', 'True')
c = env.company
print("CHECK base.url:", p.get_param('web.base.url'))
print("CHECK company :", c.name, "| logo:", bool(c.logo), "| street:", c.street)
env.cr.commit()
EOF

echo "[+] 4. Restarting Odoo"
docker compose restart odoo

echo "[+] 5. wkhtmltopdf version (must say 'with patched qt')"
docker compose exec -T odoo wkhtmltopdf --version

echo
echo "Next: Settings > Companies -> fill name + address, upload logo."
echo "Then hard-refresh the browser (Ctrl+Shift+R) and print the invoice again."
} 2>&1 | tee /tmp/odoo_fix.txt
