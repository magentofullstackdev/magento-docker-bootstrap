#!/usr/bin/env bash
# =====================================================================
# Create a new Magento / MageOS project in /var/www/html (httpdocs/ on the
# host) with Composer. Called by `make create-project`, which fills in:
#
#   CP_REPO      Composer repository URL
#   CP_PACKAGE   project package
#   CP_VERSION   version or constraint
# =====================================================================
set -euo pipefail

: "${CP_REPO:?}" "${CP_PACKAGE:?}" "${CP_VERSION:?}"
cd /var/www/html

die() { printf '✗ %s\n' "$*" >&2; exit 1; }

if [[ -f composer.json ]]; then
    die "httpdocs/ already holds a project (composer.json). An interrupted download is finished with 'make composer-install'."
fi

# Composer wants an empty folder. The checkout's own .gitkeep is the only
# thing removed for it; anything else is yours and stops the command.
leftover="$(find . -mindepth 1 -maxdepth 1 ! -name .gitkeep | sort | head -n 6)"
if [[ -n "$leftover" ]]; then
    printf '✗ httpdocs/ is not empty, nothing was changed. Found:\n' >&2
    printf '%s\n' "$leftover" | sed 's|^\./|    |' >&2
    exit 1
fi
rm -f .gitkeep

echo ">> composer create-project ${CP_PACKAGE} ${CP_VERSION} (${CP_REPO})"
composer create-project --no-install --repository-url="$CP_REPO" "$CP_PACKAGE" . "$CP_VERSION"

# Composer 2.9+ refuses to resolve to a package version with a known
# security advisory, and most releases pin at least one (see docs/INSTALL.md).
# Resolve once without that block to get a lock file, then ask Composer
# which packages are affected and exempt exactly those, by name, in the
# project. The variable is ignored by Composer versions that do not block.
echo ">> resolving dependencies"
COMPOSER_NO_BLOCKING=1 composer update --no-install

affected="$(composer audit --locked --format=json 2>/dev/null \
    | php -r '$r = json_decode(stream_get_contents(STDIN), true);
              echo json_encode(array_keys($r["advisories"] ?? []), JSON_UNESCAPED_SLASHES);' \
    || true)"
if [[ -n "$affected" && "$affected" != "[]" ]]; then
    if composer config --json policy.advisories.ignore "$affected" 2>/dev/null; then
        cat <<NOTE

!  This release pins packages that have known security advisories:
     ${affected}
   Composer refuses them by default, so they are now listed under
   config.policy.advisories.ignore in composer.json. That keeps
   'composer require' and 'composer update' working; every other package
   is still checked. Background: docs/INSTALL.md, "Composer refuses to
   install: security advisories".

NOTE
    fi
fi

echo ">> composer install"
for attempt in 1 2 3; do
    if composer install; then break; fi
    [[ "$attempt" -lt 3 ]] || die "composer install failed. 'make composer-install' picks up where it stopped."
    echo "!  download interrupted, trying again ($((attempt + 1))/3)"
done

echo "✓ project created in httpdocs/. Next: make install"
