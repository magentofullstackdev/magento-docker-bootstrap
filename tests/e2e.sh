#!/usr/bin/env bash
# =====================================================================
# End-to-end test: a real store, from `make configure` to a storefront
# that answers, on a throwaway copy of this checkout.
#
#   tests/e2e.sh [preset|answers-file] [repository-url] [keep]
#   make test-e2e [PRESET=mageos-latest] [REPO=https://mirror.mage-os.org/] [KEEP=1] [NEW=1] [SAMPLE_DATA=yes]
#
# What runs: configure, up, create-project, install, then checks on the
# storefront, the admin login, REST, GraphQL, search, cache, sessions, mail,
# Varnish and RabbitMQ (when the stack has them), a second store view on a
# domain of its own (EXTRA_DOMAINS), make doctor, the bin/ wrappers and the
# database snapshots. Needs Docker and network access and takes 10-20
# minutes, most of it Composer.
#
# NEW=1 (E2E_NEW=1 without make) takes the four steps in one `make new`.
# SAMPLE_DATA=yes (E2E_SAMPLE_DATA=yes) adds the sample catalog, with
# `make sample-data` or through `make new`, and checks it: 5-10 minutes more.
#
# The copy lives in a temporary folder and is its own Compose project
# (bootstrap-e2e), so your .env, httpdocs/ and database are never touched.
# A store is about 130,000 files: where /tmp is a memory-backed file
# system with few inodes, point TMPDIR at a folder on disk
# (TMPDIR=~/.cache/bootstrap-e2e make test-e2e).
# On Linux it publishes nothing on the host and runs next to a project that
# is up. On macOS / Windows it publishes the usual ports: stop other
# projects first, or let it run behind the shared router:
#   PUBLISH_PORTS=proxy make test-e2e
# (any OS; ports 80 and 443 of this machine must be free or already the
# router's. A router this test starts is removed again at the end.)
#
# Magento presets download from repo.magento.com, which needs Marketplace
# keys. Without keys, pass the Mage-OS mirror as the repository:
#   make test-e2e PRESET=magento-latest REPO=https://mirror.mage-os.org/
#
# Settings that are not wizard questions come from the environment:
#   USE_RABBITMQ=yes make test-e2e
# E2E_PROJECT changes the Compose project name (default bootstrap-e2e), for
# a second run next to one that is still going.
#
# Exit code: 0 when every check passes, 1 otherwise.
# =====================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-mageos-latest}"
REPOSITORY="${2:-}"
KEEP="${3:-}"
PROJECT="${E2E_PROJECT:-bootstrap-e2e}"
NEW="${E2E_NEW:-}"
SAMPLE="${E2E_SAMPLE_DATA:-}"
[[ "$NEW" =~ ^(no|0|false)$ ]] && NEW=""
[[ "$SAMPLE" =~ ^(no|0|false)$ ]] && SAMPLE=""
HOST="${PROJECT}.local"

PASSED=0
FAILED=0
pass() { printf '✓ %s\n' "$*"; PASSED=$((PASSED + 1)); }
fail() { printf '✗ %s\n' "$*"; FAILED=$((FAILED + 1)); }
info() { printf '  %s\n' "$*"; }
step() { printf '\n=== %s (%s) ===\n' "$*" "$(date +%H:%M:%S)"; }

command -v docker >/dev/null 2>&1 || { echo "✗ docker is required"; exit 1; }
command -v curl   >/dev/null 2>&1 || { echo "✗ curl is required"; exit 1; }

W="$(mktemp -d "${TMPDIR:-/tmp}/${PROJECT}.XXXXXX")"
# PUBLISH_PORTS=proxy: was the router there before this run (then it is not
# ours to remove), and its network?
if docker container inspect magento-router >/dev/null 2>&1; then ROUTER_WAS=1; else ROUTER_WAS=0; fi
if docker network inspect magento-router >/dev/null 2>&1; then ROUTER_NET_WAS=1; else ROUTER_NET_WAS=0; fi
LOG="$W/e2e.log"
dc()    { (cd "$W" && docker compose "$@"); }
mk()    { (cd "$W" && make --no-print-directory "$@"); }
php_x() { dc exec -T -u www-data php-fpm bash -c "cd /var/www/html && $1"; }

teardown() {
    if [[ -n "$KEEP" ]]; then
        printf '\nKEEP is set: the stack stays up in %s\n' "$W"
        printf '  remove it with: (cd %s && docker compose down -v) && rm -rf %s\n' "$W" "$W"
        return
    fi
    step "teardown"
    if [[ "$FAILED" -gt 0 ]]; then
        cp "$LOG" "${TMPDIR:-/tmp}/${PROJECT}-failed.log" 2>/dev/null \
            && info "full log kept in ${TMPDIR:-/tmp}/${PROJECT}-failed.log"
    fi
    if [[ -f "$W/compose.yaml" ]]; then
        dc down -v --remove-orphans >>"$LOG" 2>&1 || true
        docker image ls --format '{{.Repository}}:{{.Tag}}' \
            | grep -E "^${PROJECT}-(php-fpm|web|nodejs|opensearch):" \
            | xargs -r docker image rm >>"$LOG" 2>&1 || true
        # The router this run started. It stays when another project is
        # behind it (router.sh refuses), and so does a network in use.
        if grep -q '^PUBLISH_PORTS=proxy$' "$W/.env" 2>/dev/null && [[ "$ROUTER_WAS" -eq 0 ]]; then
            bash "$W/dockerimages/bin/router.sh" down >>"$LOG" 2>&1 || true
            [[ "$ROUTER_NET_WAS" -eq 1 ]] || docker network rm magento-router >>"$LOG" 2>&1 || true
        fi
    fi
    rm -rf "$W"
}
abort() {
    fail "$*"
    info "last lines of the log:"
    tail -n 25 "$LOG" | sed 's/^/    /'
    teardown
    printf '\npassed: %d   failed: %d\n' "$PASSED" "$FAILED"
    exit 1
}

# ---------------------------------------------------------------- copy
step "throwaway copy in $W"
# A stack left behind by an interrupted run uses the same project name.
docker compose -p "$PROJECT" down -v --remove-orphans >/dev/null 2>&1 || true
tar -C "$REPO_ROOT" \
    --exclude=./.git --exclude=./.env --exclude=./compose.yaml --exclude=./Makefile.local \
    --exclude='./httpdocs/*' --exclude='./db_dumps/*' \
    --exclude='./dockerimages/config/nginx/certs/*' \
    --exclude='./dockerimages/config/nginx/conf.d/default.conf' \
    -cf - . | tar -C "$W" -xf -
mkdir -p "$W/httpdocs" "$W/db_dumps" "$W/dockerimages/config/nginx/certs"
touch "$W/httpdocs/.gitkeep"

# The checks that follow `make up` and `make create-project`. As functions,
# because `make new` runs both steps in one go.
checks_after_up() {
    info "php:      $(php_x 'php -v | head -n1')"
    info "composer: $(php_x 'composer --version 2>/dev/null | head -n1')"
    info "www-data: $(dc exec -T php-fpm id www-data)  (host $(id -u):$(id -g))"
    plugins="$(dc exec -T php-fpm curl -fsS http://opensearch:9200/_cat/plugins | awk '{print $2}' | sort | tr '\n' ' ')"
    if [[ "$plugins" == *analysis-icu* && "$plugins" == *analysis-phonetic* ]]; then
        pass "OpenSearch has the analysis-icu and analysis-phonetic plugins"
    else
        fail "OpenSearch plugins missing: $plugins"
    fi
    # Xdebug looks for the IDE under this name on every PHP run.
    hdi="$(dc exec -T php-fpm getent hosts host.docker.internal 2>>"$LOG" | awk '{print $1; exit}')"
    if [[ -n "$hdi" ]]; then pass "php-fpm resolves host.docker.internal ($hdi)"; else fail "php-fpm cannot resolve host.docker.internal"; fi
    xd="$(dc exec -T php-fpm php -r 'echo extension_loaded("xdebug") ? "on" : "off";' 2>>"$LOG")"
    if [[ "$xd" == off ]]; then pass "Xdebug is off after make up"; else fail "Xdebug is '$xd' after make up (expected off)"; fi
    # Proxy mode: ports 80 and 443 belong to the router, which knows the project.
    if [[ "${PUBLISH_PORTS:-yes}" == "proxy" ]]; then
        bound="$(docker inspect "$(dc ps -q web)" --format '{{len .HostConfig.PortBindings}}' 2>>"$LOG")"
        if [[ "$bound" == 0 ]] && grep -q "${PROJECT}-web-1" <<<"$(mk router 2>>"$LOG")"; then
            pass "proxy mode: the web container publishes no port and stands behind the router"
        else
            fail "proxy mode: web publishes ${bound:-?} ports, the router says: $(mk router 2>&1 | tr '\n' ' ')"
        fi
    fi
}
checks_after_create() {
    info "advisory exemptions: $(php_x 'composer config policy.advisories.ignore 2>/dev/null' | tr -d '\n' | cut -c1-300)"
    if php_x 'composer update --dry-run --no-interaction --no-progress >/tmp/update-dry.log 2>&1'; then
        pass "composer update resolves with advisory blocking on"
    else
        fail "composer update is blocked: $(php_x 'tail -n3 /tmp/update-dry.log' | tr '\n' ' ' | cut -c1-200)"
    fi
    owner="$(stat -c '%u:%g' "$W/httpdocs/composer.json" 2>/dev/null || stat -f '%u:%g' "$W/httpdocs/composer.json")"
    if [[ "$owner" == "$(id -u):$(id -g)" ]]; then
        pass "files in httpdocs/ belong to the host user ($owner)"
    else
        fail "httpdocs/composer.json is owned by $owner, not $(id -u):$(id -g)"
    fi
}
# Reads the .env of the copy and sets how the checks reach the stack.
load_env() {
    set -a
    # shellcheck disable=SC1091
    . "$W/.env"
    set +a
    info "$FLAVOUR $MAGENTO_VERSION / PHP $PHP_VERSION / $DB_ENGINE $DB_VERSION / OpenSearch $OPENSEARCH_VERSION / $CACHE_ENGINE / varnish=$USE_VARNISH rabbitmq=${USE_RABBITMQ:-no} ports=${PUBLISH_PORTS:-yes}"
    if [[ "${PUBLISH_PORTS:-yes}" == "no" ]]; then
        WEB_ADDR="10.10.${DOCKER_SUBNET_BASE}.4"
        MAIL_URL="http://10.10.${DOCKER_SUBNET_BASE}.8:8025"
    elif [[ "${PUBLISH_PORTS:-yes}" == "proxy" ]]; then
        # Every request below goes through the router; Mailpit has a host
        # port of the project's own.
        WEB_ADDR="127.0.0.1"
        MAIL_URL="http://localhost:$(( 20000 + DOCKER_SUBNET_BASE * 10 + 2 ))"
    else
        WEB_ADDR="127.0.0.1"
        MAIL_URL="http://localhost:8025"
    fi
    CURL=(curl -sk --max-time 180 --resolve "${HOST}:443:${WEB_ADDR}")
}
code()  { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@"; }
mails() { curl -s --max-time 10 "${MAIL_URL}/api/v1/messages" | grep -oE '"total":[0-9]+' | head -n1 | cut -d: -f2; }

if [[ -n "$NEW" ]]; then
    # ---------------------------------------------------------- make new
    # The whole way in one command, from a checkout without a .env.
    step "make new ($CONFIG${SAMPLE:+, with sample data})"
    new_args=(USE_NODE=no)
    if [[ -f "$CONFIG" ]]; then
        sed -e "s/^PROJECT_NAME=.*/PROJECT_NAME=${PROJECT}/" -e "s/^SITE_HOST=.*/SITE_HOST=${HOST}/" "$CONFIG" > "$W/e2e-answers.env"
        new_args+=(FILE="$W/e2e-answers.env")
    else
        new_args+=(PRESET="$CONFIG" PROJECT_NAME="$PROJECT" DOMAIN="$HOST")
    fi
    [[ -n "$REPOSITORY" ]] && new_args+=(REPO="$REPOSITORY")
    [[ -n "$SAMPLE" ]] && new_args+=(SAMPLE_DATA=yes)
    t0=$(date +%s)
    mk new "${new_args[@]}" >"$LOG" 2>&1 || abort "make new"
    pass "make new: $(php_x 'bin/magento --version 2>/dev/null | head -n1') installed in $(( $(date +%s) - t0 ))s"
    load_env
    if grep -q 'make sethostip' <<<"$(tail -n 8 "$LOG")"; then
        pass "make new ends by naming the one step left (make sethostip)"
    else
        fail "make new does not end with the make sethostip hint"
    fi
    checks_after_up
    checks_after_create
else
    # -------------------------------------------------------- configure
    step "make configure ($CONFIG)"
    if [[ -f "$CONFIG" ]]; then
        # An answers file: only the project name and domain are replaced.
        sed -e "s/^PROJECT_NAME=.*/PROJECT_NAME=${PROJECT}/" -e "s/^SITE_HOST=.*/SITE_HOST=${HOST}/" "$CONFIG" > "$W/e2e-answers.env"
        mk configure FILE="$W/e2e-answers.env" >"$LOG" 2>&1 || abort "configure"
    else
        mk configure PRESET="$CONFIG" PROJECT_NAME="$PROJECT" DOMAIN="$HOST" USE_NODE=no >"$LOG" 2>&1 || abort "configure"
    fi
    pass "configure"
    # An admin of our own, so the login check below proves that make install
    # takes it from .env (it once created admin / admin123 whatever .env said).
    sed -i.bak -e 's/^ADMIN_USER=.*/ADMIN_USER=e2eadmin/' -e 's/^ADMIN_PASSWORD=.*/ADMIN_PASSWORD=E2ePass2026x/' "$W/.env" && rm -f "$W/.env.bak"
    load_env

    # --------------------------------------------------------------- up
    step "make up"
    t0=$(date +%s)
    mk up >>"$LOG" 2>&1 || { dc ps; abort "make up"; }
    pass "make up: every service healthy after $(( $(date +%s) - t0 ))s"
    checks_after_up
    # A request before any code is there: Varnish must not keep nginx's 404.
    if "${CURL[@]}" -o /dev/null "https://${HOST}/" 2>>"$LOG"; then
        pass "nginx answers on https://${HOST}/ (${WEB_ADDR})"
    else
        fail "nginx does not answer on ${WEB_ADDR}:443"
    fi

    # --------------------------------------------------- create-project
    step "make create-project"
    t0=$(date +%s)
    if [[ -n "$REPOSITORY" ]]; then
        mk create-project REPO="$REPOSITORY" >>"$LOG" 2>&1 || abort "create-project"
    else
        mk create-project >>"$LOG" 2>&1 || abort "create-project"
    fi
    pass "create-project: $(php_x 'bin/magento --version 2>/dev/null | head -n1') ($(( $(date +%s) - t0 ))s)"
    checks_after_create

    # ---------------------------------------------------------- install
    step "make install"
    t0=$(date +%s)
    mk install >>"$LOG" 2>&1 || abort "make install"
    pass "make install ($(( $(date +%s) - t0 ))s)"

    if [[ -n "$SAMPLE" ]]; then
        step "make sample-data"
        t0=$(date +%s)
        mk sample-data >>"$LOG" 2>&1 || abort "make sample-data"
        pass "make sample-data ($(( $(date +%s) - t0 ))s)"
    fi
fi

# ----------------------------------------------------------------- checks
step "storefront, admin, APIs"
t0=$(date +%s)
c="$(code "https://${HOST}/health_check.php")"
if [[ "$c" == 200 ]]; then
    pass "health_check.php 200, $(( $(date +%s) - t0 ))s after make install returned"
else
    fail "health_check.php -> $c"
fi
# The first hit compiles and generates static content in developer mode.
c="$(code -L "https://${HOST}/")";      if [[ "$c" == 200 ]]; then pass "storefront home 200"; else fail "storefront home -> $c"; fi
c="$(code -L "https://${HOST}/admin")"; if [[ "$c" == 200 ]]; then pass "admin login page 200"; else fail "admin -> $c"; fi

# The admin of .env logs in. Behind the login a stock Magento shows the
# dashboard (make install switches the two-factor login off there); Mage-OS
# keeps the second factor and sends its set-up mail, which Mailpit catches.
env_php() { php_x "php -r '\$e = include \"app/etc/env.php\"; echo $1;'" 2>>"$LOG"; }
m0="$(mails)"
key="$("${CURL[@]}" -L -c "$W/admin.jar" "https://${HOST}/admin/" | grep -oE 'name="form_key"[^>]*value="[^"]+"' | head -n1 | sed -E 's/.*value="([^"]+)".*/\1/')"
landing="$("${CURL[@]}" -L -b "$W/admin.jar" -c "$W/admin.jar" -o "$W/admin.html" -w '%{url_effective}' \
    --data-urlencode "form_key=${key}" \
    --data-urlencode "login[username]=${ADMIN_USER}" \
    --data-urlencode "login[password]=${ADMIN_PASSWORD}" \
    "https://${HOST}/admin/")"
info "$(grep -m1 'admin two-factor login' "$LOG" | sed 's/^ *//')"
if [[ "$FLAVOUR" == "magento" ]]; then
    if grep -q 'class="admin-user' "$W/admin.html" && [[ "$landing" != *tfa* ]]; then
        pass "admin login as ${ADMIN_USER} (from .env) reaches the dashboard, no second factor"
    else
        fail "admin login as ${ADMIN_USER} does not reach the dashboard (landed on ${landing})"
    fi
else
    sleep 3
    m1="$(mails)"
    if [[ "$landing" == *tfa* && "${m1:-0}" -gt "${m0:-0}" ]]; then
        pass "admin login as ${ADMIN_USER} (from .env) is accepted; the second factor stays on and its set-up mail reached Mailpit"
    else
        fail "admin login as ${ADMIN_USER}: landed on ${landing}, mails ${m0:-?} -> ${m1:-?} (expected the two-factor page and one mail)"
    fi
fi
c="$(code "https://${HOST}/rest/V1/directory/countries")"
if [[ "$c" == 200 ]]; then pass "REST /V1/directory/countries 200"; else fail "REST -> $c"; fi
g="$("${CURL[@]}" -H 'Content-Type: application/json' -d '{"query":"{ storeConfig { store_code base_currency_code } }"}' "https://${HOST}/graphql")"
if [[ "$g" == *'"store_code"'* ]]; then pass "GraphQL storeConfig"; else fail "GraphQL -> ${g:0:200}"; fi

if [[ -n "$SAMPLE" ]]; then
    step "sample data"
    rows() { php_x "n98-magerun2.phar db:query \"SELECT COUNT(*) AS n FROM $1\"" 2>>"$LOG" | tr -dc '0-9'; }
    n="$(rows catalog_product_entity)"
    if [[ "${n:-0}" -ge 2000 ]]; then pass "the catalog holds $n products"; else fail "the catalog holds '${n}' products (expected about 2000)"; fi
    n="$(rows "catalog_product_entity WHERE type_id = 'downloadable'")"
    if [[ "${n:-0}" -ge 1 ]]; then pass "downloadable products are there ($n)"; else fail "no downloadable products: their files were not found"; fi
    n="$(rows cms_block)"; w="$(rows widget_instance)"
    if [[ "${n:-0}" -ge 10 && "${w:-0}" -ge 1 ]]; then pass "CMS blocks ($n) and widgets ($w)"; else fail "CMS blocks: '${n}', widgets: '${w}'"; fi
    page="$("${CURL[@]}" -L "https://${HOST}/gear/bags.html")"
    if grep -q 'product-item-link' <<<"$page" && grep -qE 'media/catalog/product/[^"]+\.jpg' <<<"$page"; then
        pass "a category page lists products with their images"
    else
        fail "the category page /gear/bags.html shows no products"
    fi
fi

step "indexers and search"
if php_x 'bin/magento indexer:reindex' >>"$LOG" 2>&1; then pass "indexer:reindex"; else fail "indexer:reindex"; fi
idx="$(dc exec -T php-fpm curl -fsS 'http://opensearch:9200/_cat/indices?h=index' | tr '\n' ' ')"
if [[ "$idx" == *magento2* ]]; then pass "OpenSearch holds the catalog indices"; else fail "no Magento index in OpenSearch: $idx"; fi
c="$(code "https://${HOST}/catalogsearch/result/?q=bag")"
if [[ "$c" == 200 ]]; then pass "catalog search page 200"; else fail "catalog search -> $c"; fi

step "cache and sessions"
if php_x 'bin/magento cache:flush' >>"$LOG" 2>&1; then pass "cache:flush"; else fail "cache:flush"; fi
code -L "https://${HOST}/" >/dev/null
code "https://${HOST}/customer/account/login/" -c "$W/cookies.txt" >/dev/null
ks="$(dc exec -T redis sh -c '(valkey-cli info keyspace 2>/dev/null || redis-cli info keyspace)' | tr -d '\r' | grep '^db' | tr '\n' ' ')"
if [[ "$ks" == *db0:* ]]; then pass "cache keys in the cache service (db0)"; else fail "no cache keys in db0 ($ks)"; fi
if [[ "$ks" == *db2:* ]]; then pass "sessions in the cache service (db2)"; else fail "no session keys in db2 ($ks)"; fi
mc="$(env_php '$e["session"]["redis"]["max_concurrency"] ?? 0')"
if [[ "${mc:-0}" -ge 20 ]]; then pass "session max_concurrency is $mc"; else fail "session max_concurrency is '${mc}' (Magento's default of 6 loses requests of a slow admin page)"; fi

step "mail"
m0="$(mails)"
r="$("${CURL[@]}" -H 'Content-Type: application/json' \
    -d '{"customer":{"email":"e2e@example.com","firstname":"E2E","lastname":"Test"},"password":"Compat-Test-2026!"}' \
    "https://${HOST}/rest/V1/customers")"
if [[ "$r" == *'"id"'* ]]; then pass "customer created over REST"; else fail "customer create -> ${r:0:300}"; fi
sleep 3
m1="$(mails)"
if [[ "${m1:-0}" -gt "${m0:-0}" ]]; then
    pass "the welcome mail reached Mailpit (${m0:-0} -> ${m1:-0} messages)"
else
    fail "no mail in Mailpit after the customer was created (${m0:-?} -> ${m1:-?})"
fi
php_x "php -r 'exit(mail(\"plain@example.com\", \"e2e plain mail\", \"body\") ? 0 : 1);'" >>"$LOG" 2>&1
sleep 2
m2="$(mails)"
if [[ "${m2:-0}" -gt "${m1:-0}" ]]; then pass "PHP mail() reached Mailpit"; else fail "PHP mail() did not reach Mailpit"; fi

if [[ "$USE_VARNISH" == "yes" ]]; then
    step "Varnish"
    hdr() { "${CURL[@]}" -D - -o /dev/null "https://${HOST}/" | tr -d '\r' | grep -iE '^(x-varnish|x-magento-cache-debug):' | tr '\n' ' '; }
    # Nothing is set here: make install has to leave Magento connected.
    app="$(php_x 'bin/magento config:show system/full_page_cache/caching_application' 2>>"$LOG" | tr -d '[:space:]')"
    purge="$(env_php '($e["http_cache_hosts"][0]["host"] ?? "-") . ":" . ($e["http_cache_hosts"][0]["port"] ?? "-")')"
    if [[ "$app" == 2 && "$purge" == "varnish:80" ]]; then
        pass "make install connected Magento to Varnish (page cache application 2, purge to $purge)"
    else
        fail "Magento is not connected to Varnish (caching application '$app', purge host '$purge')"
    fi
    hdr >/dev/null
    h="$(hdr)"
    if grep -qiE 'x-magento-cache-debug: *HIT|x-varnish: *[0-9]+ +[0-9]+' <<<"$h"; then pass "Varnish serves a cache hit"; else fail "no Varnish hit on the second request ($h)"; fi
    php_x 'bin/magento cache:flush full_page >/dev/null'
    h="$(hdr)"
    if grep -qiE 'x-magento-cache-debug: *MISS' <<<"$h" || ! grep -qiE 'x-varnish: *[0-9]+ +[0-9]+' <<<"$h"; then
        pass "cache:flush purges Varnish"
    else
        fail "Varnish still serves the old page after the flush ($h)"
    fi
fi

# A second store view on a domain of its own. EXTRA_DOMAINS makes nginx
# serve the domain and hand Magento the store code, puts the name into the
# certificate and lets php-fpm resolve it. The domain is not under SITE_HOST,
# so the certificate's wildcard does not cover it by itself.
step "a second domain for a second store view"
EXTRA_HOST="${PROJECT}-second.test"
cat > "$W/e2e-store.php" <<'PHP'
<?php
chdir('/var/www/html');
require 'app/bootstrap.php';
$om = \Magento\Framework\App\Bootstrap::create(BP, $_SERVER)->getObjectManager();
$om->get(\Magento\Framework\App\State::class)->setAreaCode('adminhtml');
$default = $om->get(\Magento\Store\Model\StoreManagerInterface::class)->getDefaultStoreView();
$store = $om->create(\Magento\Store\Model\Store::class);
$store->setCode('second')->setName('Second')->setWebsiteId($default->getWebsiteId())
    ->setGroupId($default->getStoreGroupId())->setIsActive(1)->setSortOrder(10)->save();
echo 'store view second: id ', $store->getId(), "\n";
PHP
if dc exec -T -u www-data php-fpm php < "$W/e2e-store.php" >>"$LOG" 2>&1; then
    pass "a second store view exists (code: second)"
else
    fail "the second store view could not be created"
fi
sed -i.bak "s/^EXTRA_DOMAINS=.*/EXTRA_DOMAINS=${EXTRA_HOST}:second/" "$W/.env" && rm -f "$W/.env.bak"
if mk rebuild-config >>"$LOG" 2>&1 && mk up >>"$LOG" 2>&1; then
    pass "make rebuild-config && make up apply EXTRA_DOMAINS=${EXTRA_HOST}:second"
else
    fail "make rebuild-config && make up with EXTRA_DOMAINS"
fi
# The address of the store view is the user's to set, as in docs/INSTALL.md.
php_x "bin/magento config:set --scope=stores --scope-code=second web/unsecure/base_url https://${EXTRA_HOST}/ \
    && bin/magento config:set --scope=stores --scope-code=second web/secure/base_url https://${EXTRA_HOST}/ \
    && bin/magento indexer:reindex && bin/magento cache:flush" >>"$LOG" 2>&1 \
    || fail "the base URLs of the second store view could not be set"
CURL+=(--resolve "${EXTRA_HOST}:443:${WEB_ADDR}")
"${CURL[@]}" -L -o "$W/second.html" "https://${EXTRA_HOST}/"
c="$(code -L "https://${EXTRA_HOST}/")"
if [[ "$c" == 200 ]] && grep -q "https://${EXTRA_HOST}/" "$W/second.html" && ! grep -q "https://${HOST}/" "$W/second.html"; then
    pass "https://${EXTRA_HOST}/ answers 200 as the second store view (its links carry its own domain)"
else
    fail "https://${EXTRA_HOST}/ -> $c, or the page is not the second store view's"
fi
"${CURL[@]}" -L -o "$W/first.html" "https://${HOST}/"
if grep -q "https://${HOST}/" "$W/first.html" && ! grep -q "https://${EXTRA_HOST}/" "$W/first.html"; then
    pass "https://${HOST}/ is still the default store view"
else
    fail "the home page of ${HOST} carries links of ${EXTRA_HOST}"
fi
# The certificate nginx presents when asked for the new name.
if grep -q 'does match' <<<"$(dc exec -T web sh -c "openssl s_client -connect 127.0.0.1:443 -servername '${EXTRA_HOST}' </dev/null 2>/dev/null | openssl x509 -noout -checkhost '${EXTRA_HOST}'" 2>>"$LOG")"; then
    pass "the certificate nginx presents covers ${EXTRA_HOST}"
else
    fail "the certificate does not cover ${EXTRA_HOST}"
fi
if [[ -n "$(dc exec -T php-fpm getent hosts "$EXTRA_HOST" 2>>"$LOG")" ]]; then
    pass "php-fpm resolves ${EXTRA_HOST}"
else
    fail "php-fpm cannot resolve ${EXTRA_HOST}"
fi

# make doctor on a store that works: everything passes, except that the
# throwaway domains are not in /etc/hosts (writing them needs sudo).
step "make doctor"
doctor_out="$(mk doctor 2>>"$LOG")"
printf '%s\n' "$doctor_out" >>"$LOG"
other="$(grep '^✗' <<<"$doctor_out" | grep -v '^✗ hosts-file' | cut -c1-200)"
if [[ -z "$other" ]] && grep -q '^✓ pages' <<<"$doctor_out" && grep -q '^✓ mail' <<<"$doctor_out" \
   && grep -q '^✓ database' <<<"$doctor_out" && grep -q '^✓ base-url' <<<"$doctor_out" \
   && grep -q "^✓ extra-domains .*${EXTRA_HOST} opens the store view second" <<<"$doctor_out" \
   && { [[ "${PUBLISH_PORTS:-yes}" != "proxy" ]] || grep -q "^✓ router .*${EXTRA_HOST}" <<<"$doctor_out"; }; then
    pass "make doctor finds nothing to repair ($(grep -c '^✓' <<<"$doctor_out") checks pass; the hosts entry is not written here)"
else
    fail "make doctor reports: ${other:-a missing check}"
    grep -A3 '^✗' <<<"$doctor_out" | sed 's/^/    /' | head -n 16
fi
if [[ "$USE_VARNISH" == "yes" ]]; then
    if grep -q '^✓ varnish-purge' <<<"$doctor_out"; then pass "make doctor sees a cached page and its purge"; else fail "make doctor: no '✓ varnish-purge' line"; fi
fi

if [[ "${USE_RABBITMQ:-no}" == "yes" ]]; then
    step "RabbitMQ"
    amqp="$(php_x "php -r '\$e = include \"app/etc/env.php\"; echo \$e[\"queue\"][\"amqp\"][\"host\"] ?? \"-\";'")"
    if [[ "$amqp" == "rabbitmq" ]]; then pass "Magento is configured for RabbitMQ"; else fail "env.php queue host is '$amqp'"; fi
    queues="$(dc exec -T rabbitmq rabbitmqctl -q list_queues name 2>/dev/null | grep -c . || true)"
    if [[ "${queues:-0}" -gt 0 ]]; then pass "Magento declared its queues in RabbitMQ ($queues)"; else fail "no queues in RabbitMQ"; fi
fi

step "host wrappers"
v="$("$W/bin/magento" --version 2>>"$LOG")"
if [[ "$v" == *CLI* ]]; then pass "bin/magento: $v"; else fail "bin/magento -> $v"; fi
d="$(cd "$W/httpdocs/app/etc" && "$W/bin/_container" pwd 2>>"$LOG")"
if [[ "$d" == "/var/www/html/app/etc" ]]; then pass "the wrappers follow the host folder ($d)"; else fail "wrapper workdir -> $d"; fi
if "$W/bin/composer" --version >>"$LOG" 2>&1 && "$W/bin/n98" --version >>"$LOG" 2>&1; then
    pass "bin/composer and bin/n98"
else
    fail "bin/composer or bin/n98"
fi

step "database snapshots"
marker() { php_x "n98-magerun2.phar db:query \"SELECT COUNT(*) AS n FROM core_config_data WHERE path = 'e2e/marker'\"" 2>>"$LOG" | tr -dc '0-9'; }
if mk snapshot NAME=e2e >>"$LOG" 2>&1 && compgen -G "$W/db_dumps/snapshots/*-e2e.sql.gz" >/dev/null; then
    pass "make snapshot"
else
    fail "make snapshot"
fi
php_x "n98-magerun2.phar db:query \"INSERT INTO core_config_data (scope, scope_id, path, value) VALUES ('default', 0, 'e2e/marker', '1')\"" >>"$LOG" 2>&1
before="$(marker)"
if mk snapshot-restore NAME=latest >>"$LOG" 2>&1 && [[ "$before" == "1" && "$(marker)" == "0" ]]; then
    pass "make snapshot-restore brings the saved state back"
else
    fail "snapshot-restore (marker rows before: $before, after: $(marker))"
fi
c="$(code -L "https://${HOST}/")"
if [[ "$c" == 200 ]]; then pass "storefront 200 after the restore"; else fail "storefront after the restore -> $c"; fi
# With KEEP the stack stays up for a look around, so the kill is skipped.
if [[ -z "$KEEP" ]]; then
    if mk kill >>"$LOG" 2>&1 && compgen -G "$W/db_dumps/snapshots/auto/*-before-kill.sql.gz" >/dev/null; then
        pass "make kill saved the database first"
    else
        fail "make kill left no automatic snapshot"
    fi
fi

teardown
printf '\npassed: %d   failed: %d\n' "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]]
