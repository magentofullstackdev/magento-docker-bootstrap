#!/usr/bin/env bash
# Fix ownership on the named volume Docker created as root:root. Bind
# mounts (/var/www/html, /var/www/db_dumps) are deliberately left alone:
# www-data is built with the host UID/GID, so they already match, and
# chowning them would rewrite ownership on the host.
set -e

if [[ -d /var/www/.composer ]]; then
    chown www-data:www-data /var/www/.composer 2>/dev/null || true
fi

# Xdebug follows XDEBUG from .env and is off unless that says "on": loaded,
# it slows every request and every bin/magento call down, debug session or
# not. The image ships the extension enabled, so the choice is made here,
# at each start (`make xdebug-on` / `make xdebug-off` set the key).
XDEBUG_INI="${PHP_INI_DIR:-/usr/local/etc/php}/conf.d/docker-php-ext-xdebug.ini"
case "${XDEBUG:-off}" in
    on|yes|true|1)
        if [[ ! -f "$XDEBUG_INI" ]]; then
            docker-php-ext-enable xdebug >/dev/null 2>&1 \
                || echo "!! XDEBUG=on, but the Xdebug extension could not be enabled" >&2
        fi
        ;;
    *)
        rm -f "$XDEBUG_INI"
        ;;
esac

# Hand off to the original CMD
exec "$@"
