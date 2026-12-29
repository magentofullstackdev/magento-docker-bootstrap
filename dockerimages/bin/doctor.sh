#!/usr/bin/env bash
# =====================================================================
# make doctor: is this project ready to use, and if not, what repairs it.
#
# One line per check:
#   ✓ name    what was found
#   ✗ name    what is wrong
#       ->    the command that repairs it
#   · name    worth knowing, not a fault
#
# Exit code 1 when a check fails. A check that needs an earlier one is not
# run after that one failed, so repair from the top and run it again.
#
# No setting and no data is changed. Two things leave a trace: with Varnish
# in use the page cache is cleaned once, and one test mail goes through
# Mailpit (it is deleted again).
#
# Needs Docker, and curl on the host for the page checks.
# =====================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT" || exit 2
read -r -a COMPOSE <<< "${DC:-docker compose}"
dc() { "${COMPOSE[@]}" "$@"; }

TMP="$(mktemp -d 2>/dev/null)" || TMP=""
if [[ -z "$TMP" || ! -d "$TMP" ]]; then
    echo "✗ no temporary folder could be created (is ${TMPDIR:-/tmp} full?)" >&2
    exit 2
fi
trap 'rm -rf "$TMP"' EXIT

FAILED=0
ok()   { printf '✓ %-16s %s\n' "$1" "$2"; }
note() { printf '· %-16s %s\n' "$1" "$2"; }
# bad <name> <what is wrong> [repair line]...
bad() {
    printf '✗ %-16s %s\n' "$1" "$2"
    shift 2
    local fix
    for fix in "$@"; do printf '      -> %s\n' "$fix"; done
    FAILED=$((FAILED + 1))
}
finish() {
    echo
    if [[ "$FAILED" -eq 0 ]]; then
        echo "READY: nothing to repair"
        exit 0
    fi
    if [[ "$FAILED" -eq 1 ]]; then echo "NOT READY: 1 check failed."; else echo "NOT READY: ${FAILED} checks failed."; fi
    echo "Repair from the top and run 'make doctor' again: later failures often follow from earlier ones."
    exit 1
}
# The checks below this point need what just failed.
stop() {
    echo "  (the remaining checks need this one: not run)"
    finish
}
joined() { paste -sd' ' -; }

# ---- configuration -------------------------------------------------------
if [[ ! -f .env ]]; then
    bad configuration "this checkout is not configured: .env is missing" \
        "make configure      (for a new store in one go: make new)"
    stop
fi
if [[ ! -f compose.yaml ]]; then
    bad configuration "compose.yaml is missing" "make rebuild-config"
    stop
fi
env_value() { sed -n "s/^$1=//p" .env | tail -n 1; }
HOST="$(env_value SITE_HOST)"
FLAVOUR="$(env_value FLAVOUR)"
USE_VARNISH="$(env_value USE_VARNISH)"
PUBLISH_PORTS="$(env_value PUBLISH_PORTS)"
HOST_OS="$(env_value HOST_OS)"
if [[ "$PUBLISH_PORTS" != "proxy" ]]; then
    [[ "$PUBLISH_PORTS" == "no" && "$HOST_OS" == "linux" ]] || PUBLISH_PORTS="yes"
fi
# The network of the router all projects in proxy mode share (router.sh).
ROUTER="magento-router"
# Extra domains: "domain[:code[:store|website]]", comma separated.
# EXTRA_SPEC keeps the ones that name a code, as "domain:code:type".
EXTRA_HOSTS=()
EXTRA_SPEC=""
IFS=',' read -r -a extra_entries <<< "$(env_value EXTRA_DOMAINS)"
for extra_entry in ${extra_entries[@]+"${extra_entries[@]}"}; do
    IFS=':' read -r extra_domain extra_code extra_type _ <<< "$extra_entry"
    [[ -n "$extra_domain" ]] || continue
    EXTRA_HOSTS+=("$extra_domain")
    [[ -z "$extra_code" ]] || EXTRA_SPEC+="${extra_domain}:${extra_code}:${extra_type:-store} "
done

template=""
if [[ "$(git remote get-url origin 2>/dev/null)" == *magento-docker-bootstrap* ]]; then
    template="$(git describe --tags --always 2>/dev/null || true)"
fi
# compose.yaml is generated: render it again next to the real one and compare.
if ! render_log="$(COMPOSE_OUT="$TMP/compose.yaml" bash dockerimages/bin/render-compose.sh 2>&1)"; then
    bad configuration ".env cannot be rendered: $(tail -n 1 <<<"$render_log" | cut -c1-200)" \
        "compare .env with a new one (make configure in a second checkout shows the keys)"
    stop
elif ! cmp -s "$TMP/compose.yaml" compose.yaml; then
    bad configuration "compose.yaml is not what .env and this checkout produce (.env was edited, or the checkout updated)" \
        "make rebuild-config && make up"
else
    ok configuration ".env and compose.yaml agree${template:+ (template ${template})}"
fi

# ---- containers ----------------------------------------------------------
if ! docker info >/dev/null 2>&1; then
    bad docker "the Docker daemon does not answer" \
        "start Docker (Linux: sudo systemctl start docker; macOS / Windows: open Docker Desktop)"
    stop
fi
services="$(dc config --services 2>/dev/null | sort)"
running="$(dc ps --services --status running 2>/dev/null | sort)"
if [[ -z "$running" ]]; then
    bad containers "the stack is not running" "make up"
    stop
fi
missing="$(comm -13 <(printf '%s\n' "$running") <(printf '%s\n' "$services") | joined)"
if [[ -n "$missing" ]]; then
    bad containers "not running: ${missing}" \
        "make up      (a service that stops again: docker compose logs --tail=50 <service>)"
    stop
fi
unhealthy=""
detached=""
web_ip=""
web_name=""
for id in $(dc ps -q); do
    # The address on the project's own network: in proxy mode the web
    # container has a second one, on the router's.
    read -r name health ip < <(docker inspect "$id" --format \
        '{{index .Config.Labels "com.docker.compose.service"}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{range $network, $at := .NetworkSettings.Networks}}{{if ne $network "'"$ROUTER"'"}}{{$at.IPAddress}}{{end}}{{end}}')
    [[ "$health" == "healthy" || "$health" == "none" ]] || unhealthy+="${name} (${health}) "
    [[ -n "${ip:-}" ]] || detached+="${name} "
    if [[ "$name" == "web" ]]; then
        web_ip="${ip:-}"
        web_name="$(docker inspect "$id" --format '{{.Name}}')"
        web_name="${web_name#/}"
    fi
done
if [[ -n "$detached" ]]; then
    bad containers "without a network address: ${detached% }" "make stop && make up"
    stop
elif [[ -n "$unhealthy" ]]; then
    bad containers "not healthy: ${unhealthy% }" "docker compose logs --tail=50 <service>      (then: make up)"
    stop
fi
# A container keeps the configuration it was created with: compare it with
# what compose.yaml says now.
stale=""
if hashes="$(dc config --hash '*' 2>/dev/null)" && [[ -n "$hashes" ]]; then
    for id in $(dc ps -q); do
        read -r name hash < <(docker inspect "$id" --format \
            '{{index .Config.Labels "com.docker.compose.service"}} {{index .Config.Labels "com.docker.compose.config-hash"}}')
        grep -qx "${name} ${hash}" <<<"$hashes" || stale+="${name} "
    done
fi
if [[ -n "$stale" ]]; then
    bad containers "older than the configuration: ${stale% } (.env or compose.yaml changed since they started)" "make up"
else
    ok containers "$(wc -l <<<"$services" | tr -d ' ') services running and healthy"
fi

in_php() { dc exec -T -u www-data php-fpm "$@"; }

if in_php getent hosts host.docker.internal >/dev/null 2>&1 </dev/null; then
    ok debug-host "php-fpm resolves host.docker.internal"
else
    bad debug-host "php-fpm cannot resolve host.docker.internal: Xdebug finds no IDE, and with Xdebug on every request waits for the lookup" \
        "make rebuild-config && make up"
fi

# On Linux a bind mount keeps numeric owners, so www-data must carry your ids.
if [[ "$HOST_OS" == "linux" && "$(id -u)" -ne 0 ]]; then
    inside="$(dc exec -T php-fpm sh -c 'echo "$(id -u www-data):$(id -g www-data)"' 2>/dev/null </dev/null | tr -d '\r')"
    mine="$(id -u):$(id -g)"
    foreign="$(find httpdocs -maxdepth 3 ! -user "$(id -u)" -print -quit 2>/dev/null)"
    if [[ "$inside" != "$mine" ]]; then
        bad file-owner "www-data in the container is ${inside}, you are ${mine}: files Magento writes will not be yours" \
            "set HOST_UID=$(id -u) and HOST_GID=$(id -g) in .env" \
            "make rebuild-config && docker compose build php-fpm web nodejs && make up"
    elif [[ -n "$foreign" ]]; then
        bad file-owner "httpdocs/ holds files that are not yours (for example ${foreign})" \
            "sudo chown -R $(id -u):$(id -g) httpdocs"
    else
        ok file-owner "www-data in the container carries your ids (${mine})"
    fi
fi

# ---- Magento -------------------------------------------------------------
if [[ ! -f httpdocs/composer.json ]]; then
    bad magento "no project in httpdocs/" \
        "make create-project && make install      (your own code or a dump: docs/INSTALL.md)"
    stop
fi
if [[ ! -f httpdocs/vendor/autoload.php ]]; then
    bad magento "the Composer packages are not installed (no vendor/autoload.php)" "make composer-install"
    stop
fi
if [[ ! -f httpdocs/app/etc/env.php ]]; then
    bad magento "not installed: app/etc/env.php is missing" \
        "make install      (with a database dump: make import-db FILE=...)"
    stop
fi

# Everything Magento knows about itself, read in one start of the framework.
# DOCTOR_HOSTS: the domains this stack serves. DOCTOR_EXTRA: the extra ones
# that open a store view or a website of their own.
DOMAINS="$HOST${EXTRA_HOSTS[*]:+ ${EXTRA_HOSTS[*]}}"
cat > "$TMP/facts.php" <<'PHP'
<?php
error_reporting(E_ALL & ~E_DEPRECATED);
chdir('/var/www/html');
$fact = static function (string $name, $value): void {
    echo 'FACT ', $name, '=', trim(str_replace(["\r", "\n"], ' ', (string) $value)), "\n";
};
try {
    require 'app/bootstrap.php';
    $om = \Magento\Framework\App\Bootstrap::create(BP, $_SERVER)->getObjectManager();
    $env = include BP . '/app/etc/env.php';
    $modules = $om->get(\Magento\Framework\Module\ModuleListInterface::class);
    $config = $om->get(\Magento\Framework\App\Config\ScopeConfigInterface::class);
    $resource = $om->get(\Magento\Framework\App\ResourceConnection::class);
    $db = $resource->getConnection();
    $t = static fn (string $name): string => $resource->getTableName($name);

    $product = 'unknown';
    $lock = json_decode((string) @file_get_contents(BP . '/composer.lock'), true);
    foreach ($lock['packages'] ?? [] as $package) {
        if (preg_match('#^([^/]+)/product-(community|enterprise)-edition$#', $package['name'], $m)) {
            $product = $m[1] . ' ' . $m[2] . ' ' . $package['version'];
            break;
        }
    }
    $fact('product', $product);
    $fact('installed', isset($env['install']['date']) ? 1 : 0);
    $fact('mode', $env['MAGE_MODE'] ?? 'default');
    $fact('maintenance', is_file(BP . '/var/.maintenance.flag') ? 1 : 0);
    $fact('admin', $env['backend']['frontName'] ?? 'admin');
    $fact('second_factor', implode(' ', array_filter(
        ['Magento_TwoFactorAuth', 'Magento_AdminAdobeImsTwoFactorAuth', 'MageOS_PasskeyAuth'],
        static fn (string $name): bool => $modules->has($name)
    )));

    $invalid = [];
    foreach ($om->create(\Magento\Indexer\Model\Indexer\CollectionFactory::class)->create()->getItems() as $indexer) {
        if ($indexer->getStatus() === 'invalid') {
            $invalid[] = $indexer->getId();
        }
    }
    $fact('invalid_indexers', implode(' ', $invalid));

    // Addresses saved in the database (or pinned in env.php) that belong to
    // another place: the store then redirects there, or refuses the login.
    $served = array_filter(explode(' ', (string) getenv('DOCTOR_HOSTS')));
    $rows = $db->fetchAll(
        'select scope, scope_id, path, value from ' . $t('core_config_data')
        . " where path in ('web/unsecure/base_url', 'web/secure/base_url', 'web/cookie/cookie_domain')"
    );
    foreach (['unsecure/base_url', 'secure/base_url', 'cookie/cookie_domain'] as $key) {
        [$group, $field] = explode('/', $key);
        $pinned = $env['system']['default']['web'][$group][$field] ?? null;
        if ($pinned !== null) {
            $rows[] = ['scope' => 'env.php', 'scope_id' => 0, 'path' => 'web/' . $key, 'value' => $pinned];
        }
    }
    $foreignUrls = [];
    $foreignCookies = [];
    $defaultUrl = '';
    foreach ($rows as $row) {
        $value = trim((string) $row['value']);
        if ($value === '' || strpos($value, '{{') !== false) {
            continue;
        }
        $where = $row['scope'] . ($row['scope'] === 'default' || $row['scope'] === 'env.php' ? '' : '/' . $row['scope_id']);
        if ($row['path'] === 'web/cookie/cookie_domain') {
            $domain = ltrim($value, '.');
            $fits = false;
            foreach ($served as $host) {
                $fits = $fits || $host === $domain || substr($host, -strlen('.' . $domain)) === '.' . $domain;
            }
            if (!$fits) {
                $foreignCookies[] = $where . '=' . $value;
            }
            continue;
        }
        if ($row['scope'] === 'default' && $row['path'] === 'web/secure/base_url') {
            $defaultUrl = $value;
        }
        if (!in_array((string) parse_url($value, PHP_URL_HOST), $served, true)) {
            $foreignUrls[] = $where . ':' . substr($row['path'], 4) . '=' . $value;
        }
    }
    $fact('base_url', $defaultUrl);
    $fact('foreign_urls', implode(' ', $foreignUrls));
    $fact('foreign_cookies', implode(' ', $foreignCookies));

    // Extra domains: the store view or website each one opens has to exist,
    // and the address Magento has for it has to be that domain. A website
    // opens its default store view.
    $extra = [];
    foreach (array_filter(explode(' ', (string) getenv('DOCTOR_EXTRA'))) as $entry) {
        [$domain, $code, $type] = explode(':', $entry);
        if ($type === 'website') {
            $storeCode = $db->fetchOne(
                'select s.code from ' . $t('store_website') . ' w'
                . ' join ' . $t('store_group') . ' g on g.group_id = w.default_group_id'
                . ' join ' . $t('store') . ' s on s.store_id = g.default_store_id'
                . ' where w.code = ?',
                [$code]
            );
        } else {
            $storeCode = $db->fetchOne('select code from ' . $t('store') . ' where code = ?', [$code]);
        }
        if (!is_string($storeCode) || $storeCode === '') {
            $extra[] = $domain . '=missing';
            continue;
        }
        $url = (string) $config->getValue('web/secure/base_url', 'stores', $storeCode);
        $at = strpos($url, '{{') === false ? (string) parse_url($url, PHP_URL_HOST) : $domain;
        $extra[] = $domain . '=' . ($at === $domain ? 'ok' : 'at:' . $at);
    }
    $fact('extra_domains', implode(' ', $extra));

    $engine = (string) $config->getValue('catalog/search/engine');
    $fact('search_engine', $engine);
    $fact('search_host', (string) $config->getValue('catalog/search/' . $engine . '_server_hostname'));

    $fact('mail_disabled', (int) $config->getValue('system/smtp/disable'));
    $fact('mail_transport', (string) $config->getValue('system/smtp/transport'));
    $fact('mail_host', (string) $config->getValue('system/smtp/host'));

    $fact('caching_application', (string) $config->getValue('system/full_page_cache/caching_application'));
    $fact('purge_hosts', implode(' ', array_map(
        static fn (array $h): string => $h['host'] . ':' . ($h['port'] ?? ''),
        $env['http_cache_hosts'] ?? []
    )));
    $fact('page_cache', $om->get(\Magento\Framework\App\Cache\StateInterface::class)->isEnabled('full_page') ? 1 : 0);

    $fact('session_save', $env['session']['save'] ?? 'files');
    $fact('session_concurrency', (int) ($env['session']['redis']['max_concurrency'] ?? 0));
    $fact('cron_last', (string) $db->fetchOne('select max(finished_at) from ' . $t('cron_schedule')));
    $fact('complete', 1);
} catch (\Throwable $e) {
    echo 'FACTERROR ', str_replace(["\r", "\n"], ' ', get_class($e) . ': ' . $e->getMessage()), "\n";
}
PHP
facts="$(dc exec -T -u www-data -e DOCTOR_HOSTS="$DOMAINS" -e DOCTOR_EXTRA="${EXTRA_SPEC% }" php-fpm php -d memory_limit=1G < "$TMP/facts.php" 2>&1)"
fact() { sed -n "s/^FACT $1=//p" <<<"$facts" | head -n 1; }

if [[ "$(fact complete)" != "1" ]]; then
    reason="$(sed -n 's/^FACTERROR //p' <<<"$facts" | head -n 1)"
    [[ -n "$reason" ]] || reason="$(grep -vE '^(FACT |[[:space:]]*$)' <<<"$facts" | head -n 3 | joined)"
    reason="$(sed -E 's/<[^>]+>//g' <<<"$reason" | cut -c1-300)"
    if grep -qiE 'SQLSTATE|Connection refused|getaddrinfo|No such host|redis|Cm_Cache|No alive nodes|OpenSearch' <<<"$reason"; then
        bad magento "does not start: ${reason}" \
            "app/etc/env.php has to name the services of this stack: database host 'db', cache and sessions 'redis', search 'opensearch', queue 'rabbitmq'" \
            "a working sample: dockerimages/config/php-fpm/users/env.sample.php"
    else
        bad magento "does not start: ${reason}" \
            "bin/magento setup:upgrade      (after new code or a new dump; details: httpdocs/var/log/exception.log)"
    fi
    stop
fi

if [[ "$(fact installed)" != "1" ]]; then
    bad magento "setup:install did not finish: env.php has no install date" \
        "make install      (with a database dump: make import-db FILE=...)"
    stop
fi
ok magento "$(fact product), $(fact mode) mode"
wanted="$(env_value MAGENTO_VERSION)"
if [[ -n "$wanted" && "$(fact product)" != *" ${wanted}"* ]]; then
    note version ".env configures the stack for ${FLAVOUR} ${wanted}, the code is $(fact product): check PHP and search versions against it"
fi

if [[ "$(fact maintenance)" == "1" ]]; then
    bad maintenance "maintenance mode is on: every page answers 503" "bin/magento maintenance:disable"
    stop
fi

if in_php bin/magento setup:db:status >/dev/null 2>&1 </dev/null; then
    ok database "schema and data match the code"
else
    bad database "the database is behind the code (new modules, or a dump from another version)" \
        "bin/magento setup:upgrade"
fi

stale_indexers="$(fact invalid_indexers)"
if [[ -z "$stale_indexers" ]]; then
    ok indexers "all valid"
else
    bad indexers "to rebuild: ${stale_indexers}" "make reindex"
fi

foreign_urls="$(fact foreign_urls)"
foreign_cookies="$(fact foreign_cookies)"
if [[ -n "$foreign_urls" ]]; then
    fixes=()
    if [[ "$foreign_urls" =~ (^| )default: ]]; then
        fixes+=("bin/magento config:set web/unsecure/base_url https://${HOST}/" "bin/magento config:set web/secure/base_url https://${HOST}/")
    fi
    if [[ "$foreign_urls" =~ (websites|stores)/ ]]; then
        fixes+=("a website or store view: bin/n98 config:store:delete web/secure/base_url --scope=<websites|stores> --scope-id=<id>      (the same for web/unsecure/base_url)")
    fi
    if [[ "$foreign_urls" == *env.php:* ]]; then
        fixes+=("app/etc/env.php pins the address (system > default > web): change it in that file")
    fi
    bad base-url "addresses of another place: ${foreign_urls}  (the store redirects there)" "${fixes[@]}" "make cache-flush"
elif [[ -n "$foreign_cookies" ]]; then
    bad base-url "cookie domain of another place: ${foreign_cookies}  (logins and the cart do not stick)" \
        "bin/n98 config:store:delete web/cookie/cookie_domain --all && make cache-flush"
else
    ok base-url "${HOST}$([[ -n "$(fact base_url)" ]] || echo ' (no address saved: Magento follows the request)')"
fi

# Each extra domain: its store view or website exists, and the address
# Magento has for it is that domain.
extra_ready=""
if [[ "${#EXTRA_HOSTS[@]}" -gt 0 ]]; then
    extra_state="$(fact extra_domains)"
    extra_wrong=""
    extra_fixes=()
    extra_good=""
    for extra_domain in "${EXTRA_HOSTS[@]}"; do
        spec="$(tr ' ' '\n' <<<"$EXTRA_SPEC" | awk -F: -v d="$extra_domain" '$1 == d { print; exit }')"
        if [[ -z "$spec" ]]; then
            extra_good+="${extra_domain} opens the default store, "
            continue
        fi
        IFS=':' read -r _ extra_code extra_type <<< "$spec"
        if [[ "$extra_type" == "website" ]]; then what="website"; scope="websites"; else what="store view"; scope="stores"; fi
        state="$(tr ' ' '\n' <<<"$extra_state" | awk -F= -v d="$extra_domain" '$1 == d { print $2; exit }')"
        case "$state" in
            ok)
                extra_good+="${extra_domain} opens the ${what} ${extra_code}, "
                extra_ready+="${extra_domain} "
                ;;
            at:*)
                extra_wrong+="the ${what} '${extra_code}' of ${extra_domain} has the address '${state#at:}', so its pages go there; "
                extra_fixes+=("bin/magento config:set --scope=${scope} --scope-code=${extra_code} web/unsecure/base_url https://${extra_domain}/" \
                              "bin/magento config:set --scope=${scope} --scope-code=${extra_code} web/secure/base_url https://${extra_domain}/")
                ;;
            *)
                extra_wrong+="${extra_domain} opens the ${what} '${extra_code}', which this Magento does not have; "
                extra_fixes+=("create the ${what} '${extra_code}' in the admin (Stores > All Stores), or correct EXTRA_DOMAINS in .env and run: make rebuild-config && make up")
                ;;
        esac
    done
    if [[ -n "$extra_wrong" ]]; then
        bad extra-domains "${extra_wrong%; }" "${extra_fixes[@]}" "make cache-flush"
    else
        ok extra-domains "${extra_good%, }"
    fi
fi

engine="$(fact search_engine)"
search_host="$(fact search_host)"
if [[ -z "$search_host" ]]; then
    note search "engine '${engine}' has no host setting to check"
elif [[ "$search_host" == "opensearch" ]]; then
    ok search "${engine} at opensearch"
else
    bad search "Magento looks for ${engine} at '${search_host}'; in this stack it answers at 'opensearch'" \
        "bin/magento config:set catalog/search/${engine}_server_hostname opensearch" \
        "bin/magento config:set catalog/search/${engine}_server_port 9200" \
        "make reindex"
fi

# ---- reaching the store from this machine ---------------------------------
# Without published ports the web container answers on its own address. In
# proxy mode the router answers for every project and finds this one by its
# domains: it has to run, see the web container, and no other running
# project may carry one of the domains.
router_down=""
if [[ "$PUBLISH_PORTS" == "no" ]]; then web_addr="$web_ip"; else web_addr="127.0.0.1"; fi
if [[ "$PUBLISH_PORTS" == "proxy" ]]; then
    router_at="$(docker port "$ROUTER" 443/tcp 2>/dev/null | head -n 1 || true)"
    behind="$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$ROUTER" 2>/dev/null || true)"
    if [[ -z "$router_at" ]]; then
        router_down=1
        bad router "the router of PUBLISH_PORTS=proxy does not run: nothing answers on ports 80 and 443 of this machine" "make up"
    elif [[ " $behind " != *" $web_name "* ]]; then
        router_down=1
        bad router "the web container is not on the router's network, so the router cannot find this project" "make rebuild-config && make up"
    else
        # shellcheck disable=SC2086
        others="$(docker inspect $behind --format \
            '{{with index .Config.Labels "com.docker.compose.project"}}{{.}}{{else}}{{$.Name}}{{end}} {{range (index .NetworkSettings.Networks "'"$ROUTER"'").Aliases}}{{.}} {{end}}' 2>/dev/null \
            | sed 's#^/##' | awk -v own="$(env_value COMPOSE_PROJECT_NAME)" 'NF > 1 && $1 != own' || true)"
        shared=""
        for domain in $DOMAINS; do
            line="$(grep -m1 -F " ${domain} " <<<"${others} " || true)"
            [[ -z "$line" ]] || shared+="${domain} (${line%% *}), "
        done
        if [[ -n "$shared" ]]; then
            bad router "another running project carries the same domain, and the router cannot tell them apart: ${shared%, }" \
                "make stop      (in the folder of that project; or another domain here: make setdomain DOMAIN=<name>, or EXTRA_DOMAINS in .env)"
        else
            ok router "answers on ${web_addr}, ports 80 and 443, and finds this project by ${DOMAINS// /, }"
        fi
    fi
fi

resolve() {
    if command -v getent >/dev/null 2>&1; then
        getent hosts "$1" | awk '{ print $1; exit }'
    elif command -v dscacheutil >/dev/null 2>&1; then
        dscacheutil -q host -a name "$1" | awk '/^ip_address:/ { print $2; exit }'
    else
        awk -v h="$1" '!/^[[:space:]]*#/ { for (i = 2; i <= NF; i++) if ($i == h) { print $1; exit } }' /etc/hosts
    fi
}
unknown=""
elsewhere=""
known_at=""
for domain in $DOMAINS; do
    points_to="$(resolve "$domain")"
    if [[ -z "$points_to" ]]; then
        unknown+="${domain}, "
    elif [[ "$points_to" == "$web_addr" || ( "$HOST_OS" == "linux" && "$points_to" == "$web_ip" ) ]]; then
        known_at="$points_to"
    else
        elsewhere+="${domain} points at ${points_to}, "
    fi
done
if [[ "$DOMAINS" == *" "* ]]; then are="are"; else are="is"; fi
if [[ -n "$unknown" ]]; then
    if [[ "$unknown" == *", "*", " ]]; then verb="are"; it="them"; else verb="is"; it="it"; fi
    bad hosts-file "${unknown%, } ${verb} not known to this machine: the browser cannot find ${it}" "make sethostip      (asks for your sudo password)"
elif [[ -n "$elsewhere" ]]; then
    bad hosts-file "${elsewhere}this project answers at ${web_addr}" "make sethostip      (asks for your sudo password)"
else
    ok hosts-file "${DOMAINS// /, } ${are} ${known_at}"
fi

admin="$(fact admin)"
if ! command -v curl >/dev/null 2>&1; then
    note pages "curl is not installed on this machine: pages, certificate trust and Varnish are not checked"
elif [[ -n "$router_down" ]]; then
    note pages "not checked, nor the certificate and Varnish: the router has to work first (see router above)"
else
    resolve_args=()
    for domain in $DOMAINS; do resolve_args+=(--resolve "${domain}:443:${web_addr}"); done
    site() { curl -sk --max-time 120 "${resolve_args[@]}" "$@"; }
    # walk <domain> <path>: the status the page ends on. Redirects are
    # followed by hand and only on that domain (to:<host> otherwise): a store
    # with the address of another place must not make us call that place.
    walk() {
        local url="https://$1$2" code=000 next next_host
        for _ in 1 2 3 4 5 6; do
            read -r code next < <(site -o /dev/null -w '%{http_code} %{redirect_url}\n' "$url")
            [[ "${code:-000}" =~ ^30[1278]$ && -n "${next:-}" ]] || break
            next_host="$(sed -E 's#^[a-z]+://([^/:]+).*#\1#' <<<"$next")"
            if [[ "$next_host" != "$1" ]]; then code="to:${next_host}"; break; fi
            url="${next/#http:/https:}"
        done
        echo "${code:-000}"
    }
    wrong=""
    worst=""
    pages_ok=""
    # The three pages of the main domain, then the home page of each extra
    # domain that passed the check above.
    pages=("${HOST} /" "${HOST} /customer/account/login/" "${HOST} /${admin}/")
    for domain in $extra_ready; do pages+=("${domain} /"); done
    for page in "${pages[@]}"; do
        domain="${page%% *}"
        path="${page#* }"
        if [[ "$domain" == "$HOST" ]]; then label="$path"; else label="https://${domain}${path}"; fi
        code="$(walk "$domain" "$path")"
        if [[ "$code" == to:* ]]; then
            wrong+="${label} redirects to ${code#to:}, "
            worst="${worst:-redirect}"
        elif [[ "${code:-000}" != "200" ]]; then
            wrong+="${label} answers ${code:-nothing}, "
            worst="${worst:-$code}"
        fi
    done
    if [[ -z "$wrong" ]]; then
        pages_ok=1
        ok pages "home, customer login and /${admin}/ answer 200${extra_ready:+; so does the home page of ${extra_ready% }}"
    else
        case "$worst" in
            redirect) hint="a saved address of another place: see base-url above" ;;
            000)      hint="nothing answers on ${web_addr}:443: docker compose logs --tail=30 web" ;;
            502|504)  hint="docker compose logs --tail=30 php-fpm web" ;;
            503)      hint="docker compose logs --tail=30 varnish web      (with Varnish: is php-fpm up?)" ;;
            *)        hint="the reason is in httpdocs/var/log/exception.log, httpdocs/var/report/ or: docker compose logs --tail=30 php-fpm" ;;
        esac
        bad pages "${wrong%, }" "$hint"
    fi

    # The certificate nginx presents: its name and date, then whether this
    # machine trusts it.
    crt=/etc/nginx/certs/magento_site/server.crt
    if ! dc exec -T web openssl x509 -noout -checkend 0 -in "$crt" >/dev/null 2>&1 </dev/null; then
        bad certificate "expired or unreadable" "docker compose restart web      (the container issues a new one; for a trusted one: make cert)"
    else
        uncovered=""
        for domain in $DOMAINS; do
            grep -q 'does match' <<<"$(dc exec -T web openssl x509 -noout -checkhost "$domain" -in "$crt" 2>/dev/null </dev/null)" \
                || uncovered+="${domain}, "
        done
        if [[ -n "$uncovered" ]]; then
            bad certificate "does not cover ${uncovered%, }" "docker compose restart web      (the container issues a new one; for a trusted one: make cert)"
        elif curl -s -o /dev/null --max-time 60 --resolve "${HOST}:443:${web_addr}" "https://${HOST}/health_check.php" 2>/dev/null; then
            ok certificate "covers ${DOMAINS// /, } and is trusted by this machine"
        else
            ok certificate "covers ${DOMAINS// /, }; self-signed, so the browser asks once ('make cert' gives a trusted one)"
        fi
    fi

    # ---- Varnish: configured, and really purged by Magento ----------------
    if [[ "$USE_VARNISH" == "yes" ]]; then
        if [[ "$(fact caching_application)" == "2" && "$(fact purge_hosts)" == *varnish:* ]]; then
            ok varnish-settings "Magento uses Varnish and purges $(fact purge_hosts)"
            # A page served from the cache: x-magento-cache-debug says so in
            # developer mode, two ids in x-varnish in any mode.
            cached() {
                grep -qiE '^x-magento-cache-debug: *HIT|^x-varnish: *[0-9]+ +[0-9]+' \
                    <<<"$(site -o /dev/null -D - "https://${HOST}/" | tr -d '\r')"
            }
            if [[ -z "$pages_ok" ]]; then
                note varnish-purge "not checked: the pages have to answer first"
            elif [[ "$(fact page_cache)" != "1" ]]; then
                note varnish-purge "the full_page cache type is disabled, so nothing is cached (bin/magento cache:enable full_page)"
            else
                cached; if cached; then first=cached; else first=fresh; fi
                in_php bin/magento cache:clean full_page >/dev/null 2>&1 </dev/null
                if cached; then second=cached; else second=fresh; fi
                if [[ "$first" == "cached" && "$second" == "fresh" ]]; then
                    ok varnish-purge "the home page comes from the cache, and a cache clean empties it"
                elif [[ "$first" == "cached" ]]; then
                    bad varnish-purge "the home page is still served from the cache after bin/magento cache:clean" \
                        "docker compose exec -T varnish varnishadm backend.list" \
                        "the 'purge' acl in dockerimages/config/varnish/default.vcl has to cover php-fpm; then: docker compose restart varnish"
                else
                    note varnish-purge "the home page is never served from the cache (a block with cacheable=\"false\" does that), so the purge could not be checked"
                fi
            fi
        else
            bad varnish-settings "Varnish runs, but Magento does not use it (caching application '$(fact caching_application)', purge hosts '$(fact purge_hosts)')" \
                "bin/magento setup:config:set --no-interaction --http-cache-hosts=varnish:80" \
                "bin/magento config:set system/full_page_cache/caching_application 2" \
                "make cache-flush"
        fi
    fi
fi

# ---- mail ------------------------------------------------------------------
if [[ "$(fact mail_transport)" == "smtp" && ! "$(fact mail_host)" =~ ^(mailpit|mailhog)$ ]]; then
    bad mail-settings "Magento sends its mail through '$(fact mail_host)', not through Mailpit: real people can get mail from this copy" \
        "bin/magento config:set system/smtp/transport sendmail && make cache-flush"
elif [[ "$(fact mail_disabled)" == "1" ]]; then
    note mail-settings "Magento's mail is switched off (system/smtp/disable): nothing will arrive in Mailpit"
fi
if grep -qx mailpit <<<"$services"; then
    token="doctor$(date +%s)${RANDOM}"
    in_php php -r 'exit(mail("doctor@example.com", $argv[1], "Sent by make doctor.") ? 0 : 1);' "$token" >/dev/null 2>&1 </dev/null
    found=""
    for _ in 1 2 3 4 5; do
        found="$(in_php curl -s "http://mailpit:8025/api/v1/search?query=${token}" </dev/null | grep -oE '"ID":"[^"]+"' | head -n 1 | cut -d'"' -f4)"
        [[ -n "$found" ]] && break
        sleep 1
    done
    if [[ -n "$found" ]]; then
        in_php curl -s -X DELETE -H 'Content-Type: application/json' -d "{\"IDs\":[\"${found}\"]}" \
            http://mailpit:8025/api/v1/messages >/dev/null 2>&1 </dev/null
        ok mail "PHP mail() reaches Mailpit"
    else
        bad mail "a mail sent with PHP mail() does not reach Mailpit" \
            "make up      (rebuilds a php-fpm image from before Mailpit)" \
            "docker compose logs --tail=20 mailpit"
    fi
else
    note mail "this compose.yaml has no Mailpit service (an older checkout): make rebuild-config && make up"
fi

# ---- worth knowing ---------------------------------------------------------
xdebug_wanted="$(env_value XDEBUG)"
[[ "$xdebug_wanted" =~ ^(on|yes|true|1)$ ]] && xdebug_wanted=on || xdebug_wanted=off
xdebug_now="$(dc exec -T php-fpm php -r 'echo extension_loaded("xdebug") ? "on" : "off";' 2>/dev/null </dev/null)"
if [[ "$xdebug_now" != "$xdebug_wanted" ]]; then
    bad xdebug "${xdebug_now} in the container, ${xdebug_wanted} in .env: the php-fpm image predates the switch" "make up"
elif [[ "$xdebug_now" == "on" ]]; then
    note xdebug "on: every request and command looks for an IDE on port 9001 and runs slower ('make xdebug-off' when you are done)"
else
    note xdebug "off ('make xdebug-on' to debug)"
fi

second="$(fact second_factor)"
if [[ -z "$second" ]]; then
    note second-factor "the admin login asks for no second factor"
elif [[ "$FLAVOUR" == "mageos" ]]; then
    note second-factor "on, as Mage-OS ships it: the first admin login sends its set-up mail to Mailpit"
else
    note second-factor "on (${second}): the first admin login sends its set-up mail to Mailpit"
fi

if [[ "$(fact session_save)" == "redis" && "$(fact session_concurrency)" -lt 20 ]]; then
    note sessions "max_concurrency is $(fact session_concurrency) (0 = Magento's default of 6): busy admin pages can lose requests. bin/magento setup:config:set --no-interaction --session-save-redis-max-concurrency=50"
fi

cron_last="$(fact cron_last)"
if [[ -n "$cron_last" ]]; then cron_last="last job finished ${cron_last} UTC"; else cron_last="has never run"; fi
note cron "${cron_last}: nothing in this stack runs Magento's cron ('bin/magento cron:run' does it once)"
today="$(grep -cE "^\[$(date -u +%F)" httpdocs/var/log/exception.log 2>/dev/null || true)"
note exceptions "${today:-0} from today in httpdocs/var/log/exception.log"

finish
