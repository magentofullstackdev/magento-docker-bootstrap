#!/usr/bin/env bash
# =====================================================================
# Add Magento's sample data (the Luma catalog: products, categories, CMS
# pages, customers' reviews) to an installed store. Called by
# `make sample-data` and by `make new SAMPLE_DATA=yes`.
#
# Safe to run again: Composer finds the packages in place and
# setup:upgrade installs the data only once.
# =====================================================================
set -euo pipefail

cd /var/www/html

die() { printf '✗ %s\n' "$*" >&2; exit 1; }

[[ -f bin/magento ]]     || die "no Magento in httpdocs/: 'make create-project' (or bring your code in) first"
[[ -f app/etc/env.php ]] || die "Magento is not installed yet: 'make install' first"

# setup:upgrade empties generated/ and the static files. A developer store
# rebuilds them on the next request, a production one stays broken until
# it is compiled and deployed again, so that is not done behind your back.
mode="$(php -r '$e = include "app/etc/env.php"; echo $e["MAGE_MODE"] ?? "default";')"
if [[ "$mode" == "production" ]]; then
    die "the store is in production mode. Sample data is meant for development stores: 'bin/magento deploy:mode:set developer' first."
fi

# sampledata:deploy runs Composer with var/composer_home as its home, so
# Marketplace keys kept in the container's own Composer home are not seen.
# They are lent to that folder for the download and taken back afterwards,
# so no second copy of them stays in the project.
if grep -q 'repo\.magento\.com' composer.json && ! grep -qs 'repo\.magento\.com' auth.json var/composer_home/auth.json; then
    home_auth="${COMPOSER_HOME:-$HOME/.composer}/auth.json"
    lent=var/composer_home/auth.json
    if grep -qs 'repo\.magento\.com' "$home_auth"; then
        mkdir -p var/composer_home
        if [[ -f "$lent" ]]; then
            cp -p "$lent" "$lent.before-sample-data"
            take_back() { mv -f "$lent.before-sample-data" "$lent"; }
        else
            take_back() { rm -f "$lent"; }
        fi
        trap take_back EXIT
        cp "$home_auth" "$lent"
        chmod 600 "$lent"
        echo ">> Marketplace keys lent to var/composer_home/auth.json for the download"
    else
        echo "!  no keys for repo.magento.com found (auth.json in httpdocs/, or 'composer config -g http-basic.repo.magento.com <public> <private>' in the container): the download will fail"
    fi
fi

echo ">> sampledata:deploy (Composer downloads the sample data modules and media)"
bin/magento sampledata:deploy

# The media package puts the files of the downloadable products one level
# too deep; without them those products are skipped by the installer.
if [[ -d pub/media/downloadable/downloadable/files && ! -d pub/media/downloadable/files ]]; then
    mv pub/media/downloadable/downloadable/files pub/media/downloadable/files
    echo ">> moved the downloadable products' files to pub/media/downloadable/files"
fi

# The sample CMS pages look their images up in the media gallery, which is
# empty on a new store.
echo ">> media-gallery:sync"
bin/magento media-gallery:sync

echo ">> setup:upgrade (installs the data, a few minutes)"
bin/magento setup:upgrade
bin/magento indexer:reindex
bin/magento cache:flush

products="$(n98-magerun2.phar db:query 'SELECT COUNT(*) AS n FROM catalog_product_entity' 2>/dev/null | tr -dc '0-9' || true)"
echo "✓ sample data installed${products:+: ${products} products in the catalog}"
