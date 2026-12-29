#!/usr/bin/env bash
# =====================================================================
# Render compose.yaml from .env + fragment templates.
# Pure bash + envsubst — no Python, no jinja.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENV_FILE="${REPO_ROOT}/.env"
# COMPOSE_OUT renders somewhere else (make doctor compares that with the
# real file).
OUT="${COMPOSE_OUT:-${REPO_ROOT}/compose.yaml}"

[[ -f "$ENV_FILE" ]] || { echo "✗ .env not found — run 'make init' first" >&2; exit 1; }

# shellcheck disable=SC1090
set -a; . "$ENV_FILE"; set +a

# Default if .env is hand-edited and missing the var
DOCKER_SUBNET_BASE="${DOCKER_SUBNET_BASE:-5}"

# Defensive defaults for cache + Varnish image tags. The configurator
# always writes these into .env, but a hand-edited .env from an older
# checkout could be missing them - fall back to current Adobe defaults
# (Valkey 8.1, Varnish 7.7) rather than failing to render. CACHE_ENGINE
# defaults to "valkey" because Adobe stopped certifying Redis on all
# current patches.
CACHE_ENGINE="${CACHE_ENGINE:-valkey}"
REDIS_VERSION="${REDIS_VERSION:-7.4}"
VALKEY_VERSION="${VALKEY_VERSION:-8.1}"
VARNISH_VERSION="${VARNISH_VERSION:-7.7}"
N98_VERSION="${N98_VERSION:-auto}"
# Host UID/GID the container users are remapped to (see init.sh). Older
# .env files predate these keys: default to 1000:1000, the historic value.
HOST_UID="${HOST_UID:-1000}"
HOST_GID="${HOST_GID:-1000}"
# Composer image tag for the php-fpm build (composer:TAG). "2" follows the
# latest 2.x release, which is where Composer ships its security fixes.
COMPOSER_VERSION="${COMPOSER_VERSION:-2}"
# Optional RabbitMQ service (message queues). Off unless .env asks for it.
USE_RABBITMQ="${USE_RABBITMQ:-no}"
RABBITMQ_VERSION="${RABBITMQ_VERSION:-4.3}"
# Host ports. A .env from before this key keeps publishing them, as it
# always did; `make configure` picks "no" on Linux for new setups. "no" only
# works where the host can reach container IPs, which rules out Docker
# Desktop (macOS, Windows). "proxy" is the answer for those: the project
# takes neither port 80 nor 443, a router shared by all projects does and
# finds each one by its domain (dockerimages/bin/router.sh), and the other
# services get host ports of their own on 127.0.0.1.
PUBLISH_PORTS="${PUBLISH_PORTS:-yes}"
case "$PUBLISH_PORTS" in
    yes|no|proxy) ;;
    *) echo "✗ PUBLISH_PORTS in .env is '${PUBLISH_PORTS}': expected yes, no or proxy" >&2; exit 1 ;;
esac
if [[ "$PUBLISH_PORTS" == "no" && "${HOST_OS:-}" != "linux" ]]; then
    echo "!  PUBLISH_PORTS=no ignored: container IPs are reachable from the host on Linux only (PUBLISH_PORTS=proxy runs several projects at once here)" >&2
    PUBLISH_PORTS="yes"
fi
# Proxy mode: the network the router listens on, and the first host port of
# this project. The subnet number is unique per project, so the ports are.
ROUTER_NETWORK="magento-router"
PORT_BASE=""
if [[ "$PUBLISH_PORTS" == "proxy" ]]; then
    [[ "$DOCKER_SUBNET_BASE" =~ ^[0-9]{1,3}$ ]] \
        || { echo "✗ DOCKER_SUBNET_BASE in .env is '${DOCKER_SUBNET_BASE}': expected a number from 5 to 250" >&2; exit 1; }
    PORT_BASE=$(( 20000 + 10#$DOCKER_SUBNET_BASE * 10 ))
fi
export CACHE_ENGINE REDIS_VERSION VALKEY_VERSION VARNISH_VERSION N98_VERSION COMPOSER_VERSION HOST_UID HOST_GID
export USE_RABBITMQ RABBITMQ_VERSION PUBLISH_PORTS

# ---------------------------------------------------------------------
# Extra domains (multi-store, multi-website)
# ---------------------------------------------------------------------
# EXTRA_DOMAINS=de.shop.local:german,fr.shop.local:fr_site:website
# Comma separated, each entry is domain[:code[:store|website]]. nginx serves
# every domain and hands Magento the run code of the one that was asked for
# (the web container's entrypoint writes the map); a domain without a code
# opens the default store. The value is checked here, because this is the
# step every change of .env goes through.
EXTRA_DOMAINS="${EXTRA_DOMAINS:-}"
EXTRA_HOSTS=()
if [[ -n "$EXTRA_DOMAINS" ]]; then
    bad_extra() { echo "✗ EXTRA_DOMAINS in .env: $1" >&2; echo "  expected: domain[:code[:store|website]], comma separated, for example de.shop.local:german,fr.shop.local:fr_site:website" >&2; exit 1; }
    IFS=',' read -r -a extra_entries <<< "$EXTRA_DOMAINS"
    for extra_entry in "${extra_entries[@]}"; do
        IFS=':' read -r extra_domain extra_code extra_type extra_rest <<< "$extra_entry"
        [[ "$extra_domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]] \
            || bad_extra "'${extra_entry}' does not start with a domain name (lower case letters, digits, '-' and '.')"
        [[ -z "$extra_code" || "$extra_code" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] \
            || bad_extra "'${extra_code}' in '${extra_entry}' is not a store or website code (letters, digits and '_', starting with a letter)"
        [[ -z "$extra_type" || "$extra_type" == "store" || "$extra_type" == "website" ]] \
            || bad_extra "'${extra_type}' in '${extra_entry}' is neither 'store' nor 'website'"
        [[ -z "$extra_type" || -n "$extra_code" ]] \
            || bad_extra "'${extra_entry}' names a type without a code"
        [[ -z "$extra_rest" ]] || bad_extra "'${extra_entry}' has more than three parts"
        [[ "$extra_domain" != "$SITE_HOST" ]] \
            || bad_extra "'${extra_domain}' is SITE_HOST itself, which opens the default store"
        [[ " ${EXTRA_HOSTS[*]:-} " != *" ${extra_domain} "* ]] \
            || bad_extra "'${extra_domain}' is listed twice"
        EXTRA_HOSTS+=("$extra_domain")
    done
fi
export EXTRA_DOMAINS

# ---------------------------------------------------------------------
# php-fpm base image: local build or published image
# ---------------------------------------------------------------------
# The php-fpm Dockerfile has two stages. "base" is everything that does not
# depend on the host (PHP, extensions, Composer, n98) and takes minutes to
# build; the final stage adds the helper scripts and the host UID/GID
# remap and takes seconds. BASE_IMAGE selects where the final stage starts:
#   base                   -> the local "base" stage (full local build)
#   <repository>:<php>     -> the published base image (PREBUILT_IMAGES=yes)
# The published image carries the default Composer / n98 selection, so a
# pinned COMPOSER_VERSION or N98_VERSION always falls back to a local build.
#
# Repository the bootstrap publishes its php-fpm base images to (tag = PHP
# version). Empty until the first images are published; PREBUILT_PHP_IMAGE
# in .env overrides it (own registry, fork).
DEFAULT_PREBUILT_PHP_IMAGE=""
PREBUILT_IMAGES="${PREBUILT_IMAGES:-no}"
PREBUILT_PHP_IMAGE="${PREBUILT_PHP_IMAGE:-$DEFAULT_PREBUILT_PHP_IMAGE}"
PHP_BASE_IMAGE="base"
if [[ "$PREBUILT_IMAGES" == "yes" ]]; then
    if [[ "$COMPOSER_VERSION" != "2" || "$N98_VERSION" != "auto" ]]; then
        echo "!  PREBUILT_IMAGES=yes ignored: COMPOSER_VERSION / N98_VERSION is pinned, php-fpm will build locally" >&2
    elif [[ -z "$PREBUILT_PHP_IMAGE" ]]; then
        echo "✗ PREBUILT_IMAGES=yes but no image repository is set - add PREBUILT_PHP_IMAGE=<repository> to .env or use PREBUILT_IMAGES=no" >&2
        exit 1
    else
        PHP_BASE_IMAGE="${PREBUILT_PHP_IMAGE}:${PHP_VERSION}"
    fi
fi
export PHP_BASE_IMAGE

# Container IP plan (linux only). On mac we use service-name DNS.
# All IPs are 10.10.<DOCKER_SUBNET_BASE>.<last-octet>; only the last octet
# is service-specific and stays the same across projects so muscle memory
# carries over (.5 is always php-fpm, .10 is always varnish, etc.).
export DOCKER_SUBNET="10.10.${DOCKER_SUBNET_BASE}.0/24"
export DOCKER_GATEWAY="10.10.${DOCKER_SUBNET_BASE}.1"
export DB_IP="10.10.${DOCKER_SUBNET_BASE}.2"
export REDIS_IP="10.10.${DOCKER_SUBNET_BASE}.3"
export WEB_IP="10.10.${DOCKER_SUBNET_BASE}.4"
export PHP_IP="10.10.${DOCKER_SUBNET_BASE}.5"
export OPENSEARCH_IP="10.10.${DOCKER_SUBNET_BASE}.6"
export NODE_IP="10.10.${DOCKER_SUBNET_BASE}.7"
export MAIL_IP="10.10.${DOCKER_SUBNET_BASE}.8"
export PMA_IP="10.10.${DOCKER_SUBNET_BASE}.9"
export VARNISH_IP="10.10.${DOCKER_SUBNET_BASE}.10"
export RABBITMQ_IP="10.10.${DOCKER_SUBNET_BASE}.11"

# DB image + healthcheck differ between MariaDB and MySQL (MariaDB 11+
# ships only the mariadb-* client names).
if [[ "$DB_ENGINE" == "mariadb" ]]; then
    export DB_IMAGE="mariadb:${DB_VERSION}"
    export DB_VOLUME_MOUNT="./dockerimages/config/database:/etc/mysql/mariadb.conf.d/"
    export DB_ADMIN="mariadb-admin"
else
    export DB_IMAGE="mysql:${DB_VERSION}"
    export DB_VOLUME_MOUNT="./dockerimages/config/database:/etc/mysql/conf.d/"
    export DB_ADMIN="mysqladmin"
fi

# Healthchecks. `make up` / `make start` wait for them (--wait), so the
# stack is usable the moment the command returns. Docker runs the first
# check one interval after the container starts, hence the short interval;
# the retries leave room for a slow first start (new data directory,
# OpenSearch on a busy machine) before a service counts as failed.
render_healthcheck() {
    local test="$1" retries="${2:-60}" start_period="${3:-}"
    cat <<EOF
    healthcheck:
      test: ${test}
      interval: 5s
      timeout: 5s
      retries: ${retries}
EOF
    if [[ -n "$start_period" ]]; then
        echo "      start_period: ${start_period}"
    fi
}

# Network block: Linux gets static IPs; Mac/other gets plain network reference.
# An optional third argument adds a second DNS name for the service.
render_network() {
    local ip_var="$2" alias="${3:-}"
    echo "    networks:"
    if [[ "$HOST_OS" != "linux" && -z "$alias" ]]; then
        echo "      - ${PROJECT_NAME}-network"
        return 0
    fi
    echo "      ${PROJECT_NAME}-network:"
    if [[ "$HOST_OS" == "linux" ]]; then
        echo "        ipv4_address: ${!ip_var}"
    fi
    if [[ -n "$alias" ]]; then
        echo "        aliases:"
        echo "          - ${alias}"
    fi
}

# Host ports of a service. Each argument is "host:container" or "container",
# with "@n" on the ones that keep a host port in proxy mode.
#   yes    as written, on every interface
#   no     none: every service is reached on its container IP instead, so
#          several projects run side by side and nothing listens on the
#          machine's network interfaces
#   proxy  only the "@n" ones, on 127.0.0.1:<PORT_BASE + n>
render_ports() {
    local spec slot lines=""
    for spec in "$@"; do
        slot=""
        if [[ "$spec" == *@* ]]; then slot="${spec##*@}"; spec="${spec%@*}"; fi
        if [[ "$PUBLISH_PORTS" == "yes" ]]; then
            lines+="      - \"${spec}\""$'\n'
        elif [[ "$PUBLISH_PORTS" == "proxy" && -n "$slot" ]]; then
            lines+="      - \"127.0.0.1:$(( PORT_BASE + slot )):${spec##*:}\""$'\n'
        fi
    done
    [[ -z "$lines" ]] || printf '    ports:\n%s' "$lines"
}

# Networks of the web container. In proxy mode it sits on the project's
# network under its domains (php-fpm, cron and the command line reach the
# store by name) and on the router's network under the same names, which is
# how the router finds it.
render_web_network() {
    if [[ "$PUBLISH_PORTS" != "proxy" ]]; then
        render_network web WEB_IP
        return 0
    fi
    local net domain
    echo "    networks:"
    for net in "${PROJECT_NAME}-network" "$ROUTER_NETWORK"; do
        echo "      ${net}:"
        if [[ "$HOST_OS" == "linux" && "$net" != "$ROUTER_NETWORK" ]]; then
            echo "        ipv4_address: ${WEB_IP}"
        fi
        echo "        aliases:"
        for domain in "$SITE_HOST" ${EXTRA_HOSTS[@]+"${EXTRA_HOSTS[@]}"}; do
            echo "          - ${domain}"
        done
    done
    # Lets the other projects on this machine see which host ports are taken.
    cat <<EOF
    labels:
      bootstrap.port-base: "${DOCKER_SUBNET_BASE}"
EOF
}

# extra_hosts: php-fpm needs to reach SITE_HOST and the extra domains. On
# Linux point at varnish/web static IP so cron, CLI etc. resolve them; on
# Mac use host-gateway. In proxy mode the web container carries the domains
# as network aliases instead (render_web_network), on every OS.
# host.docker.internal is Xdebug's client_host. Docker Desktop provides the
# name by itself, a Linux engine does not: without the entry every PHP run
# waits for a lookup that fails (XDEBUG_CONFIG below makes Xdebug look for
# the IDE on each request), which costs seconds behind a slow resolver.
render_php_extra_hosts() {
    local domain
    if [[ "$PUBLISH_PORTS" == "proxy" ]]; then
        cat <<EOF
    extra_hosts:
      - "host.docker.internal:host-gateway"
EOF
    elif [[ "$HOST_OS" == "linux" ]]; then
        local target_ip
        if [[ "$USE_VARNISH" == "yes" ]]; then target_ip="$VARNISH_IP"; else target_ip="$WEB_IP"; fi
        cat <<EOF
    extra_hosts:
      - "host.docker.internal:host-gateway"
EOF
        for domain in "$SITE_HOST" ${EXTRA_HOSTS[@]+"${EXTRA_HOSTS[@]}"}; do
            echo "      - \"${domain}:${target_ip}\""
        done
    else
        cat <<EOF
    extra_hosts:
      - "host.docker.internal:host-gateway"
EOF
        for domain in "$SITE_HOST" ${EXTRA_HOSTS[@]+"${EXTRA_HOSTS[@]}"}; do
            echo "      - \"${domain}:host-gateway\""
        done
    fi
}

# xdebug client_host: the same name on every host. render_php_extra_hosts
# maps it to the host gateway.
export XDEBUG_CLIENT_HOST="host.docker.internal"

# ---------------------------------------------------------------------
# Begin assembly
# ---------------------------------------------------------------------
{
cat <<EOF
# =====================================================================
# Generated by dockerimages/bin/render-compose.sh — do not edit by hand.
# Re-run \`make rebuild\` after changing .env to regenerate this file.
#
# Project   : ${PROJECT_NAME}
# Domains   : ${SITE_HOST}${EXTRA_HOSTS[*]:+ ${EXTRA_HOSTS[*]}}
# Platform  : ${FLAVOUR} ${MAGENTO_VERSION}
# PHP       : ${PHP_VERSION}        Container user ids: ${HOST_UID}:${HOST_GID}
# php-fpm   : base ${PHP_BASE_IMAGE}        Composer: ${COMPOSER_VERSION}
# Database  : ${DB_ENGINE}:${DB_VERSION}
# Varnish   : ${USE_VARNISH}    Node.js: ${USE_NODE}
# RabbitMQ  : ${USE_RABBITMQ}
# Host OS   : ${HOST_OS}        Static IPs: $([[ "$HOST_OS" == linux ]] && echo "yes (${DOCKER_SUBNET})" || echo no)
# Host ports: ${PUBLISH_PORTS}$([[ "$PUBLISH_PORTS" == proxy ]] && echo " (80 and 443 through the shared router, the other services on 127.0.0.1:${PORT_BASE} and up)")
# =====================================================================
services:
  db:
    image: ${DB_IMAGE}
    shm_size: 2gb
    volumes:
      - '${PROJECT_NAME}-db:/var/lib/mysql'
      - '${DB_VOLUME_MOUNT}'
    environment:
      - MYSQL_ROOT_PASSWORD=\${MYSQL_ROOT_PASSWORD}
      - MYSQL_DATABASE=\${MYSQL_DATABASE}
      - MYSQL_USER=\${MYSQL_USER}
      - MYSQL_PASSWORD=\${MYSQL_PASSWORD}
EOF
# Over TCP on purpose: while the image initialises a new data directory its
# temporary server listens on the socket only, so the service turns healthy
# when the real server is up and not before.
render_ports "3300:3306@0"
render_healthcheck "['CMD-SHELL', 'MYSQL_PWD=\"\$\$MYSQL_ROOT_PASSWORD\" ${DB_ADMIN} ping -h 127.0.0.1 -uroot --silent']"
render_network db DB_IP

# Cache service. Adobe replaced Redis with Valkey across the 2.4.x line
# starting at 2.4.6-p11 / 2.4.7-p5 / 2.4.8 / 2.4.9 (Redis 7.2 EOS + license
# change). The service NAME stays `redis` even when running Valkey: phpredis
# and every existing app/etc/env.php connect by hostname `redis:6379` and
# Valkey is RESP-protocol-compatible, so the upstream change is transparent.
# Healthcheck binary differs (valkey-cli vs redis-cli) - pick the one the
# image actually ships.
if [[ "${CACHE_ENGINE}" == "valkey" ]]; then
cat <<EOF

  # Valkey (Adobe's current cache backend). Override CACHE_ENGINE=redis in
  # .env to fall back to Redis on legacy patches (2.4.6 pre-p11, etc).
  redis:
    image: 'valkey/valkey:${VALKEY_VERSION}-alpine'
    sysctls:
      net.core.somaxconn: 1024
    ulimits:
      nproc: 65535
      nofile:
        soft: 20000
        hard: 40000
EOF
render_ports "6379"
render_healthcheck "'valkey-cli ping || exit 1'" 12
else
cat <<EOF

  # Redis (legacy cache backend). The Magento patches this matches are
  # listed in dockerimages/bin/init.sh; for new installs Adobe recommends
  # Valkey - set CACHE_ENGINE=valkey in .env to switch.
  redis:
    image: 'redis:${REDIS_VERSION}-alpine'
    sysctls:
      net.core.somaxconn: 1024
    ulimits:
      nproc: 65535
      nofile:
        soft: 20000
        hard: 40000
EOF
render_ports "6379"
render_healthcheck "'redis-cli ping || exit 1'" 12
fi
render_network redis REDIS_IP

cat <<EOF

  web:
    build:
      context: ./dockerimages/config/nginx
      args:
        USER_UID: "${HOST_UID}"
        USER_GID: "${HOST_GID}"
    volumes:
      - ./httpdocs:/var/www/html
      - ./dockerimages/config/nginx/nginx.conf:/etc/nginx/nginx.conf
      - ./dockerimages/config/nginx/sites/:/etc/nginx/sites-available
      - ./dockerimages/config/nginx/conf.d/:/etc/nginx/conf.d
      # TLS certificate: server.crt / server.key from \`make cert\` (mkcert),
      # otherwise a self-signed one the container creates and keeps here.
      - ./dockerimages/config/nginx/certs:/etc/nginx/certs/host
    depends_on:
      - php-fpm
    environment:
      SITE_HOST: "${SITE_HOST}"
      EXTRA_DOMAINS: "${EXTRA_DOMAINS}"
      USE_VARNISH: "${USE_VARNISH}"
EOF
render_ports "80:80" "443:443"
render_web_network

cat <<EOF

  php-fpm:
    build:
      context: ./dockerimages/config/php-fpm
      # Resolve php / composer / the prebuilt base against the registry on
      # every build. Without it Docker prefers a tag that already sits in
      # the local image store (an old "composer:2", say), however stale.
      pull: true
      args:
        PHP_VERSION: "${PHP_VERSION}"
        BASE_IMAGE: "${PHP_BASE_IMAGE}"
        COMPOSER_VERSION: "${COMPOSER_VERSION}"
        N98_VERSION: "${N98_VERSION}"
        USER_UID: "${HOST_UID}"
        USER_GID: "${HOST_GID}"
    volumes:
      - ./httpdocs:/var/www/html
      - ./dockerimages/config/php-fpm/config/php-fpm.conf:/usr/local/etc/php-fpm.conf
      - ./dockerimages/config/php-fpm/config/php-fpm.ini:/usr/local/etc/php/conf.d/zzz-php-config.ini
      - ./dockerimages/config/php-fpm/config/xdebug.ini:/usr/local/etc/php/conf.d/zzz-xdebug-config.ini
      - ./dockerimages/config/php-fpm/users/.bash_history:/var/www/.bash_history
      - ./dockerimages/config/php-fpm/users/.bashrc:/var/www/.bashrc
      - ./db_dumps:/var/www/db_dumps
      - magento-composer-cache:/var/www/.composer
    environment:
      XDEBUG: "\${XDEBUG:-off}"
      XDEBUG_CONFIG: "client_host=${XDEBUG_CLIENT_HOST}"
      PHP_IDE_CONFIG: "serverName=${SITE_NAME}Docker"
      COMPOSER_MEMORY_LIMIT: 2G
      SITE_HOST: "${SITE_HOST}"
      MYSQL_DATABASE: "\${MYSQL_DATABASE}"
      MYSQL_USER: "\${MYSQL_USER}"
      MYSQL_PASSWORD: "\${MYSQL_PASSWORD}"
      ADMIN_EMAIL: "\${ADMIN_EMAIL}"
      ADMIN_USER: "\${ADMIN_USER:-admin}"
      ADMIN_PASSWORD: "\${ADMIN_PASSWORD:-admin123}"
      ADMIN_FIRSTNAME: "\${ADMIN_FIRSTNAME:-Admin}"
      ADMIN_LASTNAME: "\${ADMIN_LASTNAME:-User}"
      USE_RABBITMQ: "${USE_RABBITMQ}"
      USE_VARNISH: "${USE_VARNISH}"
    depends_on:
      - db
      - redis
      - opensearch
      - mailpit
EOF
if [[ "$USE_RABBITMQ" == "yes" ]]; then
    echo "      - rabbitmq"
fi
render_ports "9000" "9001" "9003"
# php-fpm accepts connections on 9000 (bash /dev/tcp: no extra binary, no
# PHP start-up on every check).
render_healthcheck "['CMD', 'bash', '-c', 'exec 3<>/dev/tcp/127.0.0.1/9000']" 24
render_php_extra_hosts
render_network php-fpm PHP_IP

cat <<EOF

  opensearch:
    # Official image + the analysis-icu / analysis-phonetic plugins Magento
    # requires, baked in at build time (see dockerimages/config/opensearch).
    build:
      context: ./dockerimages/config/opensearch
      args:
        OPENSEARCH_VERSION: "${OPENSEARCH_VERSION}"
    image: '${PROJECT_NAME}-opensearch:${OPENSEARCH_VERSION}'
    # OpenSearch's clean-shutdown takes ~30s by default. For a dev stack we
    # don't care about index integrity — kill it after 5s.
    stop_grace_period: 5s
    ulimits:
      memlock:
        soft: -1
        hard: -1
    environment:
      - cluster.name=docker-cluster
      - discovery.type=single-node
      - bootstrap.memory_lock=true
      # Disable everything security-related — this is a dev container, no
      # SSL certs, no admin password, no demo config installed.
      - DISABLE_SECURITY_PLUGIN=true
      - DISABLE_INSTALL_DEMO_CONFIG=true
      - OPENSEARCH_JAVA_OPTS=-Xms512m -Xmx512m
EOF
# Healthy once the node has formed its single-node cluster (yellow or
# better), which is when setup:install and the indexers can use it.
render_healthcheck "['CMD-SHELL', 'curl -fsS -o /dev/null \"http://localhost:9200/_cluster/health?wait_for_status=yellow&timeout=3s\"']" 60 30s
render_network opensearch OPENSEARCH_IP

cat <<EOF

  # Mailpit catches every mail the stack sends: web UI on 8025, SMTP on 1025.
  # It replaces MailHog (unmaintained since 2020); the "mailhog" alias keeps
  # an SMTP host stored in a project's configuration working.
  mailpit:
    image: axllent/mailpit:v1
    environment:
      # Accept whatever credentials an SMTP module has been configured with.
      MP_SMTP_AUTH_ACCEPT_ANY: "1"
      MP_SMTP_AUTH_ALLOW_INSECURE: "1"
EOF
render_ports "1025:1025@3" "8025:8025@2"
render_healthcheck "['CMD', '/mailpit', 'readyz']" 12
render_network mailpit MAIL_IP mailhog

cat <<EOF

  phpmyadmin:
    image: phpmyadmin/phpmyadmin
    environment:
      - PMA_HOST=db
      - PMA_USER=root
      - PMA_PASSWORD=\${MYSQL_ROOT_PASSWORD}
      - MYSQL_ROOT_PASSWORD=\${MYSQL_ROOT_PASSWORD}
      - UPLOAD_LIMIT=300M
    depends_on:
      - db
EOF
render_ports "8080:80@1"
render_network phpmyadmin PMA_IP

# Optional: Node.js
if [[ "$USE_NODE" == "yes" ]]; then
cat <<EOF

  nodejs:
    build:
      context: ./dockerimages/config/nodejs
      args:
        USER_UID: "${HOST_UID}"
        USER_GID: "${HOST_GID}"
        SITE_HOST: "${SITE_HOST}"
        SITE_NAME: "${SITE_NAME}"
    stdin_open: true
    tty: true
    volumes:
      - ./httpdocs:/var/www/html
EOF
render_ports "5173:5173@7"
render_network nodejs NODE_IP
fi

# Optional: Varnish. It reads the VCL once, at start, and Compose does not
# see a mounted file change. The checksum label changes with the file, so
# the `make up` after a `make rebuild-config` recreates the container and
# a new VCL takes effect without a manual restart.
#
# It also resolves every host name in the VCL (backend "web", the purge ACL)
# while loading it, and exits with code 2 if one is missing. Docker's DNS
# knows a service only once its container is started, so varnish must start
# after web, not next to it. nginx looks varnish up per request, so there is
# no cycle.
if [[ "$USE_VARNISH" == "yes" ]]; then
VCL_SUM="$(cksum < "${REPO_ROOT}/dockerimages/config/varnish/default.vcl" | cut -d' ' -f1)"
cat <<EOF

  varnish:
    image: varnish:${VARNISH_VERSION}
    labels:
      bootstrap.vcl-checksum: "${VCL_SUM}"
    depends_on:
      - php-fpm
      - web
    volumes:
      - ./dockerimages/config/varnish/default.vcl:/etc/varnish/default.vcl
    command: "-p default_keep=36000 -p default_ttl=36000 -p default_grace=36000 -f /etc/varnish/default.vcl -s malloc,1G"
EOF
render_ports "8081:80@4"
render_network varnish VARNISH_IP
fi

# Optional: RabbitMQ (AMQP on 5672, management UI on 15672). Queue contents
# are disposable in a dev stack, so there is no named volume. The fixed
# hostname keeps the node name, and with it the data directory, stable
# across container recreation.
if [[ "$USE_RABBITMQ" == "yes" ]]; then
cat <<EOF

  rabbitmq:
    image: rabbitmq:${RABBITMQ_VERSION}-management-alpine
    hostname: rabbitmq
    environment:
      # The built-in guest account only works from localhost.
      RABBITMQ_DEFAULT_USER: magento
      RABBITMQ_DEFAULT_PASS: magento
EOF
render_ports "5672:5672@6" "15672:15672@5"
render_healthcheck "['CMD', 'rabbitmq-diagnostics', '-q', 'ping']" 60 20s
render_network rabbitmq RABBITMQ_IP
fi

# Networks + volumes footer
cat <<EOF

networks:
  ${PROJECT_NAME}-network:
    driver: bridge
EOF

if [[ "$HOST_OS" == "linux" ]]; then
cat <<EOF
    ipam:
      driver: default
      config:
        - subnet: ${DOCKER_SUBNET}
          gateway: ${DOCKER_GATEWAY}
EOF
else
cat <<EOF
    ipam:
      driver: default
EOF
fi

if [[ "$PUBLISH_PORTS" == "proxy" ]]; then
cat <<EOF
  # Created by dockerimages/bin/router.sh (make up does it), shared by
  # every project in proxy mode.
  ${ROUTER_NETWORK}:
    external: true
EOF
fi

cat <<EOF

volumes:
  ${PROJECT_NAME}-db: { }
  magento-composer-cache:
      external: true
      name: magento-composer-cache
EOF

} > "$OUT"

echo "✓ rendered $OUT"
