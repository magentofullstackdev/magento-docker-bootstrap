#!/usr/bin/env bash
# =====================================================================
# Fresh Magento setup:install — runs only once per checkout (flag file).
# Reads SITE_HOST, MYSQL_*, ADMIN_*, USE_VARNISH and USE_RABBITMQ from the
# environment (compose sets them from .env).
# =====================================================================
set -euo pipefail

FLAGFILE=/var/www/html/.install-done
cd /var/www/html

if [[ -e "$FLAGFILE" ]]; then
    echo "✓ install already done — delete $FLAGFILE to re-run"
    exit 0
fi

if [[ ! -f composer.json ]]; then
    echo "✗ /var/www/html has no composer.json — drop your Magento codebase here first." >&2
    exit 1
fi

echo ">> composer install"
composer install --no-interaction

# Message queues go to RabbitMQ when the stack has it (USE_RABBITMQ=yes in
# .env); without it Magento keeps its default, the database queue.
AMQP_ARGS=()
if [[ "${USE_RABBITMQ:-no}" == "yes" ]]; then
    AMQP_ARGS=(
        --amqp-host=rabbitmq
        --amqp-port=5672
        --amqp-user=magento
        --amqp-password=magento
        --amqp-virtualhost=/
    )
fi

# With Varnish in the stack (USE_VARNISH=yes) Magento has to be told: where
# to send its purge requests here, and to use Varnish as the page cache
# after the install. Without both, Varnish caches nothing and is never
# purged.
VARNISH_ARGS=()
if [[ "${USE_VARNISH:-no}" == "yes" ]]; then
    VARNISH_ARGS=(--http-cache-hosts=varnish:80)
fi

echo ">> bin/magento setup:install"
php -d memory_limit=-1 bin/magento setup:install \
    --base-url="https://${SITE_HOST}/" \
    --base-url-secure="https://${SITE_HOST}/" \
    --db-host=db \
    --db-name="${MYSQL_DATABASE}" \
    --db-user="${MYSQL_USER}" \
    --db-password="${MYSQL_PASSWORD}" \
    --admin-firstname="${ADMIN_FIRSTNAME:-Admin}" \
    --admin-lastname="${ADMIN_LASTNAME:-User}" \
    --admin-email="${ADMIN_EMAIL}" \
    --admin-user="${ADMIN_USER:-admin}" \
    --admin-password="${ADMIN_PASSWORD:-admin123}" \
    --backend-frontname=admin \
    --currency=EUR \
    --timezone=Europe/Rome \
    --use-rewrites=1 \
    --search-engine=opensearch \
    --opensearch-host=opensearch \
    --opensearch-port=9200 \
    --opensearch-enable-auth=0 \
    --session-save=redis \
    --session-save-redis-host=redis \
    --session-save-redis-port=6379 \
    --session-save-redis-db=2 \
    --session-save-redis-max-concurrency=50 \
    --cache-backend=redis \
    --cache-backend-redis-server=redis \
    --cache-backend-redis-db=0 \
    --page-cache=redis \
    --page-cache-redis-server=redis \
    --page-cache-redis-db=1 \
    "${AMQP_ARGS[@]}" \
    "${VARNISH_ARGS[@]}" \
    --cleanup-database

bin/magento deploy:mode:set developer

# Admin two-factor login. On a stock Magento it is switched off: a local
# store has no use for it. Anywhere else it stays on, on purpose. Mage-OS has
# no Adobe IMS module, and from 4.x its passkey login for customer accounts
# depends on the two-factor module: switching one off takes the other with
# it, which is for the developer to decide.
ENABLED_MODULES="$(bin/magento module:status --enabled)"
has_module() { grep -qx "$1" <<<"$ENABLED_MODULES"; }
if has_module Magento_TwoFactorAuth && has_module Magento_AdminAdobeImsTwoFactorAuth; then
    if bin/magento module:disable Magento_TwoFactorAuth Magento_AdminAdobeImsTwoFactorAuth; then
        TWO_FACTOR_NOTE="admin two-factor login: off"
    else
        echo "!! the admin two-factor login could not be switched off (message above): it stays on" >&2
        TWO_FACTOR_NOTE="admin two-factor login: ON, switching it off failed"
    fi
elif has_module Magento_TwoFactorAuth; then
    TWO_FACTOR_MODULES="Magento_TwoFactorAuth"
    if has_module MageOS_PasskeyAuth; then
        TWO_FACTOR_MODULES+=" MageOS_PasskeyAuth"
    fi
    TWO_FACTOR_NOTE="admin two-factor login: ON (left as shipped). The first login sends its set-up mail to Mailpit.
  To switch it off: bin/magento module:disable ${TWO_FACTOR_MODULES} && bin/magento setup:upgrade"
    if has_module MageOS_PasskeyAuth; then
        TWO_FACTOR_NOTE+="
  (MageOS_PasskeyAuth, the passkey login of customer accounts, depends on it and goes off too)"
    fi
else
    TWO_FACTOR_NOTE="admin two-factor login: off (module not enabled)"
fi

if [[ "${USE_VARNISH:-no}" == "yes" ]]; then
    bin/magento config:set system/full_page_cache/caching_application 2
fi

bin/magento setup:upgrade
bin/magento cache:flush

touch "$FLAGFILE"
echo "✓ Magento installed. Visit https://${SITE_HOST}/  (admin: ${ADMIN_USER:-admin} / ${ADMIN_PASSWORD:-admin123})"
echo "  ${TWO_FACTOR_NOTE}"
if [[ "${USE_VARNISH:-no}" == "yes" ]]; then
    echo "  page cache: Varnish (purged by cache:flush / cache:clean)"
fi
