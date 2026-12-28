#!/usr/bin/env bash
# Runs at container start: picks the TLS certificate, then the vhost
# template that matches USE_VARNISH, and substitutes ${SITE_HOST} into it.
set -e

SITE_HOST="${SITE_HOST:-magento.local}"
USE_VARNISH="${USE_VARNISH:-no}"

# ---- TLS certificate ----------------------------------------------------
# The vhosts read /etc/nginx/certs/magento_site/server.{crt,key}, which are
# links to one of:
#   1. server.crt + server.key in the mounted folder
#      (dockerimages/config/nginx/certs on the host): the certificate from
#      `make cert` (mkcert), or one you put there, as long as it covers
#      SITE_HOST. Browsers trust it.
#   2. selfsigned.crt + selfsigned.key in the same folder, created here.
#      Kept on the host so it survives restarts and rebuilds and the
#      browser exception is accepted once; made again when SITE_HOST
#      changes or it is about to expire.
CERT_STORE="/etc/nginx/certs/host"
ACTIVE="/etc/nginx/certs/magento_site"

# A compose.yaml from an older checkout has no certs mount: keep the
# certificate inside the container then.
if [[ ! -d "$CERT_STORE" || ! -w "$CERT_STORE" ]]; then
    CERT_STORE="/etc/nginx/certs/local"
fi
mkdir -p "$CERT_STORE" "$ACTIVE"

# $1 = path without extension. Valid for another week and for SITE_HOST.
cert_ok() {
    [[ -s "$1.crt" && -s "$1.key" ]] \
        && openssl x509 -noout -checkend 604800 -in "$1.crt" >/dev/null 2>&1 \
        && openssl x509 -noout -checkhost "$SITE_HOST" -in "$1.crt" 2>/dev/null | grep -q 'does match'
}

if cert_ok "${CERT_STORE}/server"; then
    CERT="${CERT_STORE}/server"
    CERT_KIND="server.crt (make cert / your own)"
else
    if [[ -s "${CERT_STORE}/server.crt" ]]; then
        echo "!! certs/server.crt does not cover ${SITE_HOST} or is about to expire: run 'make cert'. Using a self-signed certificate."
    fi
    CERT="${CERT_STORE}/selfsigned"
    CERT_KIND="self-signed ('make cert' gives a browser-trusted one)"
    if ! cert_ok "$CERT"; then
        openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 825 \
            -subj "/CN=${SITE_HOST}/O=magento-docker-bootstrap" \
            -addext "subjectAltName=DNS:${SITE_HOST},DNS:*.${SITE_HOST},DNS:localhost,IP:127.0.0.1" \
            -keyout "${CERT}.key" -out "${CERT}.crt" 2>/dev/null
        # The nginx user carries the host user's ids, so the files stay
        # yours on the host.
        chown nginx:nginx "${CERT}.key" "${CERT}.crt" 2>/dev/null || true
        chmod 600 "${CERT}.key"
    fi
fi
ln -sf "${CERT}.crt" "${ACTIVE}/server.crt"
ln -sf "${CERT}.key" "${ACTIVE}/server.key"
echo ">> nginx certificate: ${CERT_KIND}"

# ---- vhost ---------------------------------------------------------------
SRC_DIR="/etc/nginx/sites-available"
DST="/etc/nginx/conf.d/default.conf"

if [[ "$USE_VARNISH" == "yes" ]] && [[ -f "${SRC_DIR}/with-varnish.conf" ]]; then
    SRC="${SRC_DIR}/with-varnish.conf"
else
    SRC="${SRC_DIR}/direct.conf"
fi

# Substitute SITE_HOST only: nginx's own $variables must stay as they are.
export SITE_HOST
envsubst '${SITE_HOST}' < "$SRC" > "$DST"

echo ">> nginx vhost: $(basename "$SRC") → $DST  (SITE_HOST=$SITE_HOST USE_VARNISH=$USE_VARNISH)"
