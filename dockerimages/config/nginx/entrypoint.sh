#!/usr/bin/env bash
# Runs at container start: writes what nginx needs to know about the extra
# domains, picks the TLS certificate, then the vhost template that matches
# USE_VARNISH, and substitutes ${SITE_HOST} into it.
set -e

SITE_HOST="${SITE_HOST:-magento.local}"
USE_VARNISH="${USE_VARNISH:-no}"

# ---- extra domains --------------------------------------------------------
# EXTRA_DOMAINS (.env, checked by render-compose.sh): comma separated
# entries of the form domain[:code[:store|website]]. The vhost templates
# include three files from this folder with a wildcard, so that they also
# load in a container whose image predates the folder:
#   domains.server-names   the extra names of the server block
#   domains.run-code       domain -> MAGE_RUN_CODE
#   domains.run-type       domain -> MAGE_RUN_TYPE (store unless said otherwise)
# A domain without a code gets no entry: Magento opens its default store.
EXTRA_DOMAINS="${EXTRA_DOMAINS:-}"
EXTRA_DIR="/etc/nginx/extra-domains"
NAMES=("$SITE_HOST")
rm -rf "$EXTRA_DIR"
mkdir -p "$EXTRA_DIR"
: > "${EXTRA_DIR}/domains.run-code"
: > "${EXTRA_DIR}/domains.run-type"
IFS=',' read -r -a extra_entries <<< "$EXTRA_DOMAINS"
for extra_entry in "${extra_entries[@]}"; do
    IFS=':' read -r extra_domain extra_code extra_type _ <<< "$extra_entry"
    [[ -n "$extra_domain" ]] || continue
    NAMES+=("$extra_domain")
    if [[ -n "$extra_code" ]]; then
        printf '%s %s;\n' "$extra_domain" "$extra_code" >> "${EXTRA_DIR}/domains.run-code"
        printf '%s %s;\n' "$extra_domain" "${extra_type:-store}" >> "${EXTRA_DIR}/domains.run-type"
    fi
done
if [[ "${#NAMES[@]}" -gt 1 ]]; then
    printf 'server_name %s;\n' "${NAMES[*]:1}" > "${EXTRA_DIR}/domains.server-names"
fi

# ---- TLS certificate ----------------------------------------------------
# The vhosts read /etc/nginx/certs/magento_site/server.{crt,key}, which are
# links to one of:
#   1. server.crt + server.key in the mounted folder
#      (dockerimages/config/nginx/certs on the host): the certificate from
#      `make cert` (mkcert), or one you put there, as long as it covers
#      SITE_HOST and every extra domain. Browsers trust it.
#   2. selfsigned.crt + selfsigned.key in the same folder, created here.
#      Kept on the host so it survives restarts and rebuilds and the
#      browser exception is accepted once; made again when a domain is
#      added or changed, or it is about to expire.
CERT_STORE="/etc/nginx/certs/host"
ACTIVE="/etc/nginx/certs/magento_site"

# A compose.yaml from an older checkout has no certs mount: keep the
# certificate inside the container then.
if [[ ! -d "$CERT_STORE" || ! -w "$CERT_STORE" ]]; then
    CERT_STORE="/etc/nginx/certs/local"
fi
mkdir -p "$CERT_STORE" "$ACTIVE"

# $1 = path without extension. Valid for another week and for every domain.
cert_ok() {
    [[ -s "$1.crt" && -s "$1.key" ]] || return 1
    openssl x509 -noout -checkend 604800 -in "$1.crt" >/dev/null 2>&1 || return 1
    local name
    for name in "${NAMES[@]}"; do
        openssl x509 -noout -checkhost "$name" -in "$1.crt" 2>/dev/null | grep -q 'does match' || return 1
    done
}

if cert_ok "${CERT_STORE}/server"; then
    CERT="${CERT_STORE}/server"
    CERT_KIND="server.crt (make cert / your own)"
else
    if [[ -s "${CERT_STORE}/server.crt" ]]; then
        echo "!! certs/server.crt does not cover ${NAMES[*]} or is about to expire: run 'make cert'. Using a self-signed certificate."
    fi
    CERT="${CERT_STORE}/selfsigned"
    CERT_KIND="self-signed ('make cert' gives a browser-trusted one)"
    if ! cert_ok "$CERT"; then
        SAN="DNS:${SITE_HOST},DNS:*.${SITE_HOST},DNS:localhost,IP:127.0.0.1"
        for name in "${NAMES[@]:1}"; do SAN+=",DNS:${name}"; done
        openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 825 \
            -subj "/CN=${SITE_HOST}/O=magento-docker-bootstrap" \
            -addext "subjectAltName=${SAN}" \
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

echo ">> nginx vhost: $(basename "$SRC") → $DST  (SITE_HOST=$SITE_HOST USE_VARNISH=$USE_VARNISH${EXTRA_DOMAINS:+ EXTRA_DOMAINS=$EXTRA_DOMAINS})"
