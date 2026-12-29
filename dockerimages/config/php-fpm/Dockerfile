# =====================================================================
# PHP-FPM image for Magento / MageOS development.
# Version chosen at build time via PHP_VERSION ARG (default 8.4).
# Includes: composer 2, n98-magerun2, xdebug 3, msmtp as sendmail (all
# mail goes to Mailpit), ImageMagick,
# bash-completion for n98 + m2install, sudoers for www-data.
#
# Two stages:
#   base   everything that does not depend on the host: PHP, extensions,
#          Composer, n98. Slow to build (minutes). This is the stage the
#          publish-images workflow pushes to the registry.
#   final  helper scripts from this checkout + www-data remapped to the
#          host UID/GID. Builds in seconds.
# BASE_IMAGE picks what the final stage starts from: the local "base"
# stage (default, full local build) or a published base image
# (PREBUILT_IMAGES=yes in .env, see dockerimages/bin/render-compose.sh).
# BuildKit skips the "base" stage entirely when it is not used.
# =====================================================================
ARG PHP_VERSION=8.4
# Tag of the official composer image the binary is copied from. "2" follows
# the latest 2.x release: Composer ships security fixes only on its newest
# minor (and on the 2.2 LTS), so a pinned minor goes stale within months.
ARG COMPOSER_VERSION=2
ARG BASE_IMAGE=base

FROM composer:${COMPOSER_VERSION} AS composer

# =====================================================================
# Stage "base": host-independent, published by CI
# =====================================================================
FROM php:${PHP_VERSION}-fpm-bookworm AS base
# Re-declared so ${PHP_VERSION} is readable inside RUN steps.
ARG PHP_VERSION

LABEL org.opencontainers.image.authors="Sergiu Ro. <sergiu@ropot.dev>"
LABEL org.opencontainers.image.source="https://ropot.dev"
LABEL org.opencontainers.image.title="magento-docker-bootstrap / php-fpm"
LABEL org.opencontainers.image.description="PHP-FPM image for Magento / MageOS development with Composer, n98-magerun2, Xdebug 3 (zero-config) and ImageMagick."
LABEL org.opencontainers.image.licenses="MIT"

ENV XDEBUG_PORT=9001
ENV MAGENTO_ROOT=/var/www/html
ENV DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------
# 1. System packages
# ---------------------------------------------------------------------
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        apt-utils ca-certificates curl \
        cron git gzip sudo zip unzip vim less \
        mariadb-client \
        rsyslog msmtp \
        bash-completion \
        libbz2-dev libmcrypt-dev libjpeg62-turbo-dev libonig-dev \
        libwebp-dev libpng-dev libfreetype6-dev libavif-dev libsodium-dev \
        libssh2-1-dev libgmp-dev libmagickwand-dev libmagickcore-dev \
        libc-client-dev libkrb5-dev libicu-dev libldap2-dev \
        libtidy-dev libxslt1-dev libyaml-dev libzip-dev \
        lsof procps \
    && if dpkg --compare-versions "${PHP_VERSION}" lt "8.4"; then \
           apt-get install -y --no-install-recommends libpspell-dev ; \
       fi \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------
# 2. PHP extensions
# ---------------------------------------------------------------------
# pspell was removed from PHP core in 8.4.
RUN set -eux; \
    EXT="bcmath ftp intl mbstring pdo_mysql soap sockets xsl zip"; \
    EXT="$EXT bz2 calendar exif gettext gmp mysqli shmop sysvmsg sysvsem sysvshm tidy pcntl"; \
    if dpkg --compare-versions "${PHP_VERSION}" lt "8.4"; then \
        EXT="$EXT pspell"; \
    fi; \
    docker-php-ext-install -j"$(nproc)" $EXT

# ---------------------------------------------------------------------
# 3. GD / LDAP / opcache
# ---------------------------------------------------------------------
RUN docker-php-ext-configure gd --with-freetype --with-webp --with-jpeg --with-avif \
    && docker-php-ext-install gd

RUN docker-php-ext-configure ldap --with-libdir=lib/$(uname -m)-linux-gnu \
    && docker-php-ext-install ldap

# opcache is statically built into PHP 8.5+ (no separate source / module).
RUN if dpkg --compare-versions "${PHP_VERSION}" lt "8.5"; then \
        docker-php-ext-install opcache ; \
    fi

# ---------------------------------------------------------------------
# 4. PECL extensions
# ---------------------------------------------------------------------
# Note: imagick 3.8.1+ (PECL, Nov 2025) builds on PHP 8.3 through 8.5. The
# github master tarball fallback stays as a safety net for the next PHP
# release that outruns PECL.
# `redis` (phpredis) is optional for Magento — without it Magento falls
# back to Predis (pure PHP) — but the C extension is significantly faster
# and is what production stacks usually run, so we install it for parity.
RUN pecl install -o -f igbinary msgpack mailparse oauth yaml redis || true \
    && (pecl install imagick \
        || pecl install imagick-3.7.0 \
        || (curl -sSL https://github.com/Imagick/imagick/archive/refs/heads/master.tar.gz \
            | tar -xz -C /tmp \
            && cd /tmp/imagick-master && phpize && ./configure && make && make install)) \
    && docker-php-ext-enable igbinary msgpack mailparse oauth yaml redis imagick || true

# ---------------------------------------------------------------------
# 5. Xdebug 3 (works with PHP 8.0+; on PHP 8.4 use latest)
# ---------------------------------------------------------------------
RUN pecl channel-update pecl.php.net \
    && pecl install xdebug \
    && docker-php-ext-enable xdebug

# ---------------------------------------------------------------------
# 6. Composer 2 + n98-magerun2 + outgoing mail
# ---------------------------------------------------------------------
# Composer comes from the official image selected by COMPOSER_VERSION (top
# of this file). Adobe's table still lists 2.10 (2.2.26+ on 2.4.6), a line
# that stopped receiving security fixes at 2.10.3; MageOS CI runs the
# current 2.11.x on every 2.4.7+ release.
COPY --from=composer /usr/bin/composer /usr/local/bin/composer

# n98-magerun2 release to bake in. "auto" = latest phar, except on PHP 8.1
# where n98 10.x no longer runs (requires PHP 8.2+) and 9.5.1 is used.
# Declared here (not at the top) so changing it only rebuilds from here on.
ARG N98_VERSION=auto
# n98-magerun2: 10.x (Aug 2026) requires PHP 8.2+, so PHP 8.1 builds get
# the last 9.x release. Any explicit N98_VERSION wins over the auto rule.
RUN set -eux; \
    n98="${N98_VERSION}"; \
    if [ "$n98" = "auto" ]; then \
        if dpkg --compare-versions "${PHP_VERSION}" lt "8.2"; then n98="9.5.1"; else n98="latest"; fi; \
    fi; \
    curl -sS -L -o /usr/local/bin/n98-magerun2.phar \
        "https://files.magerun.net/n98-magerun2-${n98}.phar"; \
    chmod +x /usr/local/bin/n98-magerun2.phar; \
    php /usr/local/bin/n98-magerun2.phar --version

# Outgoing mail: /usr/sbin/sendmail is msmtp, set up to hand every message
# to the mailpit service (web UI on port 8025), so nothing leaves the
# machine. msmtp understands the sendmail switches both PHP mail() and
# Symfony Mailer use (-t, -i, -f, recipients as arguments) and is a Debian
# package, so it exists for every architecture (the mhsendmail binary it
# replaces was amd64 only). The real sendmail MTA is no longer installed:
# a stray call to /usr/sbin/sendmail must not try to deliver to the world.
RUN printf '%s\n' \
        '# Written by the php-fpm image: deliver everything to Mailpit.' \
        'account default' \
        'host mailpit' \
        'port 1025' \
        'from magento@localhost' \
        'tls off' \
        'auth off' \
        > /etc/msmtprc \
    && ln -sf /usr/bin/msmtp /usr/sbin/sendmail \
    && /usr/sbin/sendmail --version | head -n1

# ---------------------------------------------------------------------
# 7. Bash completion for n98 + m2install
# ---------------------------------------------------------------------
RUN curl -sSL -o /etc/bash_completion.d/n98-magerun2.phar.bash \
        https://raw.githubusercontent.com/netz98/n98-magerun2/master/res/autocompletion/bash/n98-magerun2.phar.bash \
    && curl -sSL -o /etc/bash_completion.d/m2install-bash-completion \
        https://raw.githubusercontent.com/yvoronoy/m2install/master/m2install-bash-completion \
    && echo "source /etc/bash_completion" >> /root/.bashrc \
    && echo "source /etc/bash_completion" >> /var/www/.bashrc.system

# ---------------------------------------------------------------------
# Self-test of the base stage
# ---------------------------------------------------------------------
# Fails the build when a PHP extension Magento / MageOS requires is
# missing, so a broken image is never started nor published. The PECL
# extras of step 4 are installed with `|| true` (a new PHP release can
# outrun PECL), so a missing one only prints a warning here, unless
# STRICT_EXTENSIONS=1, which is what the publish workflow builds with.
ARG STRICT_EXTENSIONS=0
RUN COMPOSER_ALLOW_SUPERUSER=1 composer --version \
    && php -r ' \
        $have = array_map("strtolower", array_merge(get_loaded_extensions(), get_loaded_extensions(true))); \
        $missing = fn(array $list) => array_values(array_filter($list, fn($e) => !in_array(strtolower($e), $have, true))); \
        $required = $missing(["bcmath", "ctype", "curl", "dom", "fileinfo", "ftp", "gd", "hash", "iconv", "intl", "json", \
            "libxml", "mbstring", "openssl", "pcntl", "pcre", "pdo_mysql", "simplexml", "soap", "sockets", "sodium", \
            "xml", "xmlwriter", "xsl", "zip", "zlib", "Zend OPcache"]); \
        $extras = $missing(["igbinary", "imagick", "mailparse", "msgpack", "oauth", "redis", "xdebug", "yaml"]); \
        if ($extras) { fwrite(STDERR, "WARNING: optional PHP extensions missing: " . implode(", ", $extras) . PHP_EOL); } \
        if ($required) { fwrite(STDERR, "ERROR: required PHP extensions missing: " . implode(", ", $required) . PHP_EOL); exit(1); } \
        if ($extras && getenv("STRICT_EXTENSIONS") === "1") { fwrite(STDERR, "ERROR: STRICT_EXTENSIONS=1, refusing an incomplete image" . PHP_EOL); exit(1); } \
        echo "self-test ok: PHP ", PHP_VERSION, ", ", count($have), " extensions loaded", PHP_EOL; \
    '

# =====================================================================
# Stage "final": host-specific layer on top of the base (local stage or
# published image, see BASE_IMAGE at the top). Everything below is cheap,
# so the helper scripts always come from this checkout.
# =====================================================================
FROM ${BASE_IMAGE} AS final

# ---------------------------------------------------------------------
# 8. Helper scripts + sudoers + permissions
# ---------------------------------------------------------------------
COPY bin/* /usr/local/bin/
COPY users/.bash_history /var/www/.bash_history
COPY users/env.sample.php /var/www/env.sample.php

# Host UID/GID that www-data is remapped to (compose passes HOST_UID /
# HOST_GID from .env). Files under /var/www/html then carry the same owner
# inside and outside the container on Linux and macOS alike. Declared here
# so a different host id only rebuilds this final layer.
ARG USER_UID=1000
ARG USER_GID=1000
# Remap www-data to the host ids. `-o` allows a non-unique id so a host gid
# that already exists in the image (macOS gid 20 = Debian dialout) does not
# fail the build. Only image-internal paths are chowned here; bind mounts
# are never touched, they already belong to the host user by construction.
RUN set -eux; \
    chmod +x /usr/local/bin/install.sh /usr/local/bin/create-project.sh /usr/local/bin/sample-data.sh /usr/local/bin/user-sudoers; \
    /usr/local/bin/user-sudoers; \
    groupmod -o -g "${USER_GID}" www-data; \
    usermod -o -u "${USER_UID}" -g "${USER_GID}" www-data; \
    usermod -a -G root www-data; \
    chsh -s /bin/bash www-data; \
    chown -Rf www-data:www-data /var/www; \
    id www-data

USER root

# Entrypoint that fixes ownership on mounted volumes before php-fpm starts.
# Necessary because Docker named volumes are owned by root:root on first
# creation, but composer runs as www-data inside the container.
COPY bin/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]

CMD ["php-fpm", "-R"]
