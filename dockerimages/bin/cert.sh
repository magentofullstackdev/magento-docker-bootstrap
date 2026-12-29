#!/usr/bin/env bash
# =====================================================================
# Browser-trusted HTTPS for the local domain, with mkcert
# (https://github.com/FiloSottile/mkcert).
#
#   cert.sh install   `make cert`: make mkcert's local CA trusted on this
#                     machine (asks for your password the first time),
#                     then create the certificate for SITE_HOST and the
#                     domains of EXTRA_DOMAINS
#   cert.sh auto      `make up` / `make start`: create or renew the
#                     certificate, but only where mkcert is already set
#                     up. Never asks for anything, never fails the start.
#
# The certificate lands in dockerimages/config/nginx/certs/ as server.crt
# and server.key; the web container prefers those over the self-signed
# certificate it creates for itself. Without mkcert nothing here runs and
# HTTPS stays self-signed.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

CERT_DIR="dockerimages/config/nginx/certs"
CRT="${CERT_DIR}/server.crt"
KEY="${CERT_DIR}/server.key"
# The names the certificate was issued for. Its presence also tells a
# certificate made here apart from one you put in the folder yourself.
MARK="${CERT_DIR}/.mkcert"

say()  { printf '>> %s\n' "$*"; }
ok()   { printf '✓  %s\n' "$*"; }
die()  { printf '✗  %s\n' "$*" >&2; exit 1; }

read -r -a COMPOSE <<< "${DC:-docker compose}"
dc() { "${COMPOSE[@]}" "$@"; }

if [[ -z "${SITE_HOST:-}" && -f .env ]]; then
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
fi
[[ -n "${SITE_HOST:-}" ]] || die "SITE_HOST is not set - run 'make configure' first"

NAMES=("$SITE_HOST" "*.${SITE_HOST}" localhost 127.0.0.1)
# The extra domains (EXTRA_DOMAINS=domain[:code[:type]],...) come last, so
# that a project without them keeps the certificate it has.
IFS=',' read -r -a extra_entries <<< "${EXTRA_DOMAINS:-}"
for extra_entry in ${extra_entries[@]+"${extra_entries[@]}"}; do
    [[ -n "${extra_entry%%:*}" ]] && NAMES+=("${extra_entry%%:*}")
done

# Put in the folder by hand (company CA, another tool): never touched.
foreign() { [[ -s "$CRT" && ! -f "$MARK" ]]; }

# Issued here for exactly these names and good for another 30 days.
current() {
    [[ -s "$CRT" && -s "$KEY" && -f "$MARK" && "$(cat "$MARK")" == "${NAMES[*]}" ]] || return 1
    if command -v openssl >/dev/null 2>&1; then
        openssl x509 -noout -checkend 2592000 -in "$CRT" >/dev/null 2>&1 || return 1
    fi
}

issue() {
    mkdir -p "$CERT_DIR"
    local log
    if ! log="$(mkcert -cert-file "$CRT" -key-file "$KEY" "${NAMES[@]}" 2>&1)"; then
        printf '%s\n' "$log" >&2
        return 1
    fi
    printf '%s\n' "${NAMES[*]}" > "$MARK"

    # The web container chooses its certificate when it starts.
    local cid
    cid="$(dc ps -q web 2>/dev/null | head -n1)"
    if [[ -n "$cid" && "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" == "true" ]]; then
        dc restart web >/dev/null 2>&1 || true
    fi
}

cmd_auto() {
    command -v mkcert >/dev/null 2>&1 || return 0
    # mkcert has never been used on this machine: `make cert` sets it up.
    [[ -f "$(mkcert -CAROOT 2>/dev/null)/rootCA.pem" ]] || return 0
    if foreign || current; then return 0; fi
    if issue; then
        ok "HTTPS certificate for ${SITE_HOST}${EXTRA_DOMAINS:+ and the extra domains} created with mkcert"
    else
        printf '!  mkcert could not create a certificate - HTTPS stays self-signed\n' >&2
    fi
}

cmd_install() {
    if ! command -v mkcert >/dev/null 2>&1; then
        cat >&2 <<'HINT'
✗  mkcert is not installed. Install it once, then run 'make cert' again:

     Debian / Ubuntu   sudo apt install mkcert libnss3-tools
     Fedora            sudo dnf install mkcert nss-tools
     Arch              sudo pacman -S mkcert nss
     macOS             brew install mkcert nss
     Windows           choco install mkcert

   Until then HTTPS works with a self-signed certificate (one browser
   warning to accept).
HINT
        exit 1
    fi
    if foreign; then
        die "${CRT} was not created by 'make cert'. Move it away first if mkcert should replace it."
    fi
    say "making mkcert's local CA trusted on this machine (asks for your password the first time)"
    mkcert -install
    issue || die "mkcert could not create the certificate"
    ok "https://${SITE_HOST}/${EXTRA_DOMAINS:+ and the extra domains} now has a certificate your browsers trust (restart a browser that was already open)"
}

case "${1:-}" in
    install) cmd_install ;;
    auto)    cmd_auto ;;
    *)       die "usage: ${0##*/} install | auto" ;;
esac
