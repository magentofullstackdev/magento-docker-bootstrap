#!/usr/bin/env bash
# =====================================================================
# Smoke test for magento-docker-bootstrap.
#
# Modes:
#   ./tests/smoke.sh             # fast: configure + validate YAML, no docker run
#   ./tests/smoke.sh --full      # full: also pulls images, ups stack, curls
#
# Exit code: 0 if all scenarios pass, 1 if any fail.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

MODE="${1:-fast}"

# ---- safety --------------------------------------------------------------
# Every scenario below overwrites and then deletes .env and compose.yaml in
# the repository root. In a configured checkout that takes the project's
# configuration with it, so refuse to start there. Files left behind by an
# interrupted smoke run (project "smoketest") do not count.
smoke_owned() {
    [[ ! -e "$1" ]] || grep -qE "$2" "$1"
}
if [[ "${SMOKE_OVERWRITE:-0}" != "1" ]]; then
    if ! smoke_owned "$REPO_ROOT/.env" '^PROJECT_NAME=smoketest$' \
       || ! smoke_owned "$REPO_ROOT/compose.yaml" '^# Project +: smoketest$'; then
        cat >&2 <<'EOF'
✗ this checkout is configured: .env / compose.yaml belong to a project, and
  the smoke tests delete both files.

  Run them where neither file exists, for example in a second working tree:

      git worktree add ../bootstrap-test && make -C ../bootstrap-test test

  SMOKE_OVERWRITE=1 make test runs here anyway and removes your configuration.
EOF
        exit 1
    fi
fi

FIXTURES_DIR="$REPO_ROOT/tests/fixtures"
TEMPLATES_DIR="$REPO_ROOT/dockerimages/templates"
PASSED=0
FAILED=0
FAILED_NAMES=()

# ---- colours -------------------------------------------------------------
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
    GREEN="$(tput setaf 2)"; RED="$(tput setaf 1)"; YELLOW="$(tput setaf 3)"
    BOLD="$(tput bold)"; RESET="$(tput sgr0)"
else
    GREEN=''; RED=''; YELLOW=''; BOLD=''; RESET=''
fi

pass() { printf "${GREEN}✓${RESET} %s\n" "$*"; PASSED=$((PASSED+1)); }
fail() { printf "${RED}✗${RESET} %s\n" "$*"; FAILED=$((FAILED+1)); FAILED_NAMES+=("$1"); }
info() { printf "${YELLOW}>>${RESET} %s\n" "$*"; }
hdr()  { printf "\n${BOLD}=== %s ===${RESET}\n" "$*"; }

# ---- prerequisites -------------------------------------------------------
hdr "checking prerequisites"

command -v bash >/dev/null   || { echo "✗ bash required"; exit 1; }

if command -v docker >/dev/null 2>&1; then
    HAS_DOCKER=1
    pass "docker available"
else
    HAS_DOCKER=0
    info "docker not available — 'docker compose config' check + full mode will be skipped"
fi

if command -v python3 >/dev/null && python3 -c "import yaml" 2>/dev/null; then
    pass "python3 + pyyaml available for YAML validation"
    HAS_YAML=1
else
    info "pyyaml not available — YAML structural check skipped (still parsed by docker)"
    HAS_YAML=0
fi
echo

# ---- fixture-driven test runner ------------------------------------------
run_scenario() {
    local fixture_name="$1"
    local fixture_path="$FIXTURES_DIR/${fixture_name}.env"

    hdr "scenario: $fixture_name"

    [[ -f "$fixture_path" ]] || { fail "$fixture_name (fixture not found)"; return; }

    # 1. clean slate
    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    if [[ "$HAS_DOCKER" -eq 1 ]]; then
        docker compose -p smoketest down -v --remove-orphans 2>/dev/null || true
    fi

    # 2. configure (non-interactive)
    if ! CONFIG_FILE="$fixture_path" bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
        fail "$fixture_name (configure failed)"
        sed 's/^/    /' /tmp/smoke-configure.log
        return
    fi
    pass "configure produced .env + compose.yaml"

    # 3. validate YAML structure
    if [[ "$HAS_YAML" -eq 1 ]]; then
        if python3 -c "
import yaml, sys
d = yaml.safe_load(open('compose.yaml'))
assert 'services' in d, 'no services key'
assert 'db' in d['services'], 'no db service'
assert 'php-fpm' in d['services'], 'no php-fpm service'
assert 'web' in d['services'], 'no web service'
assert 'opensearch' in d['services'], 'no opensearch service'
env = dict(l.rstrip().split('=', 1) for l in open('.env') if '=' in l and not l.startswith('#'))
for svc in ('php-fpm', 'web'):
    args = d['services'][svc]['build']['args']
    assert str(args['USER_UID']) == env['HOST_UID'], f'{svc} USER_UID != HOST_UID'
    assert str(args['USER_GID']) == env['HOST_GID'], f'{svc} USER_GID != HOST_GID'
php_args = d['services']['php-fpm']['build']['args']
assert php_args['BASE_IMAGE'] == 'base', 'php-fpm BASE_IMAGE must default to the local base stage'
assert str(php_args['COMPOSER_VERSION']) == env['COMPOSER_VERSION'], 'php-fpm COMPOSER_VERSION != .env'
assert d['services']['php-fpm']['build'].get('pull') is True, 'php-fpm build must pull (stale local tags would win otherwise)'
svc = d['services']
# make up waits for these to turn healthy
for name in ('db', 'redis', 'opensearch', 'php-fpm', 'mailpit'):
    assert 'healthcheck' in svc[name], f'{name} has no healthcheck'
# Mailpit replaced MailHog; the old DNS name must keep resolving
assert 'mailhog' not in svc, 'the mailhog service is back'
net = next(iter(d['networks']))
assert 'mailhog' in svc['mailpit']['networks'][net]['aliases'], 'mailpit lost the mailhog alias'
# the nginx image is project independent: domain at run time, certificate from the mount
assert 'SITE_HOST' not in svc['web']['build']['args'], 'web image must not bake the domain in'
assert any('nginx/certs' in str(v) for v in svc['web']['volumes']), 'web has no certs mount'
published = sorted(n for n, c in svc.items() if 'ports' in c)
if env.get('PUBLISH_PORTS') == 'no':
    assert not published, f'PUBLISH_PORTS=no but {published} publish ports'
else:
    assert {'db', 'web', 'mailpit', 'phpmyadmin'} <= set(published), f'ports missing, only {published} publish'
# a changed VCL must recreate the varnish container on the next make up
if 'varnish' in svc:
    assert str(svc['varnish'].get('labels', {}).get('bootstrap.vcl-checksum', '')).isdigit(), 'varnish has no VCL checksum label'
    # varnish resolves the VCL's host names at start and exits if one is missing
    assert {'php-fpm', 'web'} <= set(svc['varnish']['depends_on']), 'varnish must start after php-fpm and web'
    assert 'varnish' not in svc['web'].get('depends_on', []), 'web must not wait for varnish (cycle)'
assert ('rabbitmq' in svc) == (env.get('USE_RABBITMQ') == 'yes'), 'rabbitmq service does not follow USE_RABBITMQ'
if 'rabbitmq' in svc:
    assert 'rabbitmq' in svc['php-fpm']['depends_on'] and svc['php-fpm']['environment']['USE_RABBITMQ'] == 'yes'
php = svc['php-fpm']
# Xdebug looks for the IDE under this name on every request (XDEBUG_CONFIG)
assert 'host.docker.internal:host-gateway' in php.get('extra_hosts', []), 'php-fpm cannot resolve host.docker.internal'
assert 'host.docker.internal' in php['environment']['XDEBUG_CONFIG'], 'XDEBUG_CONFIG lost its client_host'
# make install reads these; without them it ignores the admin of .env and never connects Magento to Varnish
for key in ('ADMIN_USER', 'ADMIN_PASSWORD', 'ADMIN_EMAIL', 'ADMIN_FIRSTNAME', 'ADMIN_LASTNAME'):
    assert key in str(php['environment'].get(key, '')), f'php-fpm does not get {key} from .env'
assert php['environment'].get('USE_VARNISH') == env['USE_VARNISH'], 'php-fpm USE_VARNISH does not follow .env'
# Xdebug is opt-in: the entrypoint of php-fpm reads this key at each start
assert php['environment'].get('XDEBUG') == '\${XDEBUG:-off}', 'php-fpm does not get XDEBUG from .env'
assert env.get('XDEBUG') == 'off', 'a new .env must say XDEBUG=off'
# extra domains: nginx gets the list as it is, php-fpm resolves every domain
assert 'EXTRA_DOMAINS' in env, 'a new .env must carry the EXTRA_DOMAINS key'
assert svc['web']['environment'].get('EXTRA_DOMAINS') == env['EXTRA_DOMAINS'], 'web does not get EXTRA_DOMAINS from .env'
known = [h.split(':')[0] for h in php.get('extra_hosts', [])]
for domain in [env['SITE_HOST']] + [e.split(':')[0] for e in env['EXTRA_DOMAINS'].split(',') if e]:
    assert domain in known, f'php-fpm cannot resolve {domain}'
print('services:', sorted(d['services'].keys()), 'ids:', env['HOST_UID'] + ':' + env['HOST_GID'])
" > /tmp/smoke-yaml.log 2>&1; then
            pass "compose.yaml structurally valid ($(grep services: /tmp/smoke-yaml.log | head -1))"
        else
            fail "$fixture_name (YAML validation failed)"
            sed 's/^/    /' /tmp/smoke-yaml.log
            return
        fi
    fi

    # 4. ask docker compose to validate too (catches compose-specific errors)
    if [[ "$HAS_DOCKER" -eq 1 ]]; then
        if docker compose config -q > /tmp/smoke-config.log 2>&1; then
            pass "docker compose config -q passes"
        else
            fail "$fixture_name (docker compose config failed)"
            sed 's/^/    /' /tmp/smoke-config.log
            return
        fi
    fi

    # 5. fast mode stops here. full mode actually brings the stack up.
    if [[ "$MODE" != "--full" ]]; then
        pass "$fixture_name (fast mode passed)"
        return
    fi
    if [[ "$HAS_DOCKER" -eq 0 ]]; then
        fail "$fixture_name (--full requested but docker not available)"
        return
    fi

    info "full mode — bringing stack up (this takes a few minutes the first time)"

    # 6. external volume prerequisite — compose.yaml declares
    # `magento-composer-cache` as external so it can be shared across
    # projects. On a fresh CI runner the volume doesn't exist yet, which
    # makes `docker compose up` fail with "external volume not found".
    # `docker volume create` is idempotent.
    docker volume create magento-composer-cache > /dev/null 2>&1 || true

    # 7. up, and wait for the healthchecks the way `make up` does
    if ! docker compose up -d --build --wait --wait-timeout 300 > /tmp/smoke-up.log 2>&1; then
        fail "$fixture_name (docker compose up failed)"
        tail -30 /tmp/smoke-up.log | sed 's/^/    /'
        # A host port that is taken: say by whom.
        if grep -q 'address already in use\|port is already allocated' /tmp/smoke-up.log; then
            info "listeners on this machine:"
            { ss -ltnp 2>/dev/null || netstat -ltnp 2>/dev/null || true; } | sed 's/^/    /' | head -n 40
            docker ps --format '    {{.Names}}  {{.Ports}}' | head -n 20
        fi
        docker compose down -v --remove-orphans > /dev/null 2>&1 || true
        return
    fi
    pass "containers built + started"

    # 7. wait for php-fpm to be reachable + nginx alive
    info "waiting up to 60s for nginx to respond"
    local got_response=0
    for _ in $(seq 1 30); do
        sleep 2
        if docker compose exec -T web wget -q -O /dev/null --no-check-certificate https://localhost/ 2>/dev/null \
           || docker compose exec -T web curl -sk -o /dev/null https://localhost/ 2>/dev/null; then
            got_response=1; break
        fi
    done
    if [[ $got_response -eq 1 ]]; then
        pass "nginx responding inside the network"
    else
        fail "$fixture_name (nginx did not respond after 60s)"
        docker compose ps | sed 's/^/    /'
        docker compose logs --tail=30 web | sed 's/^/    /'
    fi

    # 7b. Extra domains (EXTRA_DOMAINS of the fixture): nginx hands PHP the
    # store or website code of the domain that was asked for, through
    # Varnish too, and the certificate names every domain. A probe stands in
    # for Magento's pub/health_check.php, which the vhost passes to PHP.
    local extra got want covered entry d c t
    extra="$(sed -n 's/^EXTRA_DOMAINS=//p' .env)"
    if [[ -n "$extra" && -e httpdocs/pub ]]; then
        info "httpdocs/pub exists - extra domain check skipped"
    elif [[ -n "$extra" ]]; then
        mkdir httpdocs/pub
        printf '%s\n' '<?php echo "run=", $_SERVER["MAGE_RUN_CODE"] ?? "", "|", $_SERVER["MAGE_RUN_TYPE"] ?? "";' > httpdocs/pub/health_check.php
        probe() {
            docker compose exec -T web curl -sk -H "Host: $1" https://127.0.0.1/health_check.php 2>/dev/null || true
        }
        got="$(probe smoketest.local)"
        want="run=|"
        covered=""
        IFS=',' read -r -a entries <<< "$extra"
        for entry in "${entries[@]}"; do
            IFS=':' read -r d c t <<< "$entry"
            got+=" $(probe "$d")"
            want+=" run=${c}|${c:+${t:-store}}"
            grep -q 'does match' <<<"$(docker compose exec -T web openssl x509 -noout -checkhost "$d" \
                    -in /etc/nginx/certs/magento_site/server.crt 2>/dev/null)" \
                || covered+="$d "
        done
        rm -f httpdocs/pub/health_check.php
        rmdir httpdocs/pub
        if [[ "$got" == "$want" && -z "$covered" ]]; then
            pass "extra domains: each one gets its run code ($got) and the certificate names them"
        else
            fail "$fixture_name (extra domains: got '$got', expected '$want'; not in the certificate: '${covered:-none}')"
            docker compose logs --tail=15 web | sed 's/^/    /'
        fi
    fi

    # 8. the application user must be able to create triggers. MySQL refuses
    # that while it writes a binary log (error 1419), which broke
    # setup:install on Magento 2.4.8; server.cnf turns the log off.
    if docker compose exec -T db sh -c '
            client=$(command -v mariadb || command -v mysql)
            MYSQL_PWD="$MYSQL_PASSWORD" "$client" -h 127.0.0.1 -u"$MYSQL_USER" "$MYSQL_DATABASE" -e "
                CREATE TABLE smoke_trigger_check (id INT);
                CREATE TRIGGER smoke_trigger_check_ai AFTER INSERT ON smoke_trigger_check
                    FOR EACH ROW SET @smoke = 1;
                DROP TABLE smoke_trigger_check;"' > /tmp/smoke-trigger.log 2>&1; then
        pass "the database user can create triggers"
    else
        fail "$fixture_name (the database user cannot create triggers)"
        sed 's/^/    /' /tmp/smoke-trigger.log
    fi

    # 9. Xdebug's client_host has to resolve in php-fpm. A Linux engine does
    # not know host.docker.internal by itself, and a lookup that fails on
    # every PHP run made pages slow (seconds behind a VPN).
    if docker compose exec -T php-fpm getent hosts host.docker.internal > /tmp/smoke-hosts.log 2>&1; then
        pass "php-fpm resolves host.docker.internal ($(awk '{print $1; exit}' /tmp/smoke-hosts.log))"
    else
        fail "$fixture_name (php-fpm cannot resolve host.docker.internal)"
    fi

    # 10. Xdebug is off after a plain start (loaded, it slows every request
    # down), and the two targets switch it and say so in .env.
    xdebug_state() { docker compose exec -T php-fpm php -r 'echo extension_loaded("xdebug") ? "on" : "off";' 2>/dev/null; }
    x_start="$(xdebug_state)"
    make --no-print-directory xdebug-on > /tmp/smoke-xdebug.log 2>&1 || true
    x_on="$(xdebug_state) $(grep -c '^XDEBUG=on$' .env)"
    make --no-print-directory xdebug-off >> /tmp/smoke-xdebug.log 2>&1 || true
    x_off="$(xdebug_state) $(grep -c '^XDEBUG=off$' .env)"
    if [[ "$x_start / $x_on / $x_off" == "off / on 1 / off 1" ]]; then
        pass "Xdebug starts off; make xdebug-on and xdebug-off switch it"
    else
        fail "$fixture_name (Xdebug: expected 'off / on 1 / off 1', got '$x_start / $x_on / $x_off')"
        tail -5 /tmp/smoke-xdebug.log | sed 's/^/    /'
    fi

    # 11. make doctor on a stack without a store: the checks on the
    # configuration and the containers pass, then it stops at the missing
    # project and says what to run.
    doctor_out="$(make --no-print-directory doctor 2>&1)" && doctor_rc=0 || doctor_rc=$?
    if [[ "$doctor_rc" -ne 0 ]] \
       && grep -q '^✓ configuration' <<<"$doctor_out" && grep -q '^✓ containers' <<<"$doctor_out" \
       && grep -q '^✓ debug-host' <<<"$doctor_out" \
       && grep -q '^✗ magento .*no project in httpdocs/' <<<"$doctor_out" \
       && [[ "$(grep -c '^✗' <<<"$doctor_out")" -eq 1 ]]; then
        pass "make doctor: configuration and containers pass, then it names the missing project"
    else
        fail "$fixture_name (make doctor, exit code $doctor_rc)"
        head -n 20 <<<"$doctor_out" | sed 's/^/    /'
    fi

    # 12. tear down
    info "tearing stack down"
    docker compose down -v --remove-orphans > /dev/null 2>&1 || true
    pass "$fixture_name (full mode completed)"
}

# ---- preset-driven test runner -------------------------------------------
# Mirrors run_scenario but invokes init.sh through the PRESET= entry point.
# PROJECT_NAME / SITE_HOST / USE_NODE are passed as env vars so init.sh skips
# the prompts and validates the preset against the compatibility matrix
# exactly the way `make configure PRESET=name` would.
run_preset() {
    local preset_name="$1"
    local preset_file="$TEMPLATES_DIR/${preset_name}.env"

    hdr "preset: $preset_name"

    [[ -f "$preset_file" ]] || { fail "$preset_name (preset file not found)"; return; }

    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    if [[ "$HAS_DOCKER" -eq 1 ]]; then
        docker compose -p smoketest down -v --remove-orphans 2>/dev/null || true
    fi

    if ! PRESET="$preset_name" PROJECT_NAME=smoketest SITE_HOST=smoketest.local USE_NODE=no \
            bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
        fail "$preset_name (configure failed)"
        sed 's/^/    /' /tmp/smoke-configure.log
        return
    fi
    pass "preset produced .env + compose.yaml"

    if [[ "$HAS_YAML" -eq 1 ]]; then
        if python3 -c "
import yaml, sys
d = yaml.safe_load(open('compose.yaml'))
assert 'services' in d, 'no services key'
assert 'db' in d['services'], 'no db service'
assert 'php-fpm' in d['services'], 'no php-fpm service'
assert 'web' in d['services'], 'no web service'
assert 'opensearch' in d['services'], 'no opensearch service'
print('services:', sorted(d['services'].keys()))
" > /tmp/smoke-yaml.log 2>&1; then
            pass "compose.yaml structurally valid ($(grep services: /tmp/smoke-yaml.log | head -1))"
        else
            fail "$preset_name (YAML validation failed)"
            sed 's/^/    /' /tmp/smoke-yaml.log
            return
        fi
    fi

    if [[ "$HAS_DOCKER" -eq 1 ]]; then
        if docker compose config -q > /tmp/smoke-config.log 2>&1; then
            pass "docker compose config -q passes"
        else
            fail "$preset_name (docker compose config failed)"
            sed 's/^/    /' /tmp/smoke-config.log
            return
        fi
    fi

    pass "$preset_name (preset path validated)"
}

# ---- prebuilt php-fpm base image (render-only) ---------------------------
# PREBUILT_IMAGES=yes must point the php-fpm build at <repository>:<php>,
# and a pinned Composer / n98 version must fall back to the local base
# stage. Render-only: nothing is pulled, so the repository is a dummy.
# Extra arguments are VAR=value pairs handed to init.sh through env.
run_prebuilt_check() {
    local label="$1" expected="$2"; shift 2

    hdr "prebuilt: $label"

    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    if ! env "$@" CONFIG_FILE="$FIXTURES_DIR/minimal.env" \
            bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
        fail "prebuilt-$label (configure failed)"
        sed 's/^/    /' /tmp/smoke-configure.log
        return
    fi

    local got
    got="$(grep -m1 -E '^[[:space:]]+BASE_IMAGE:' compose.yaml \
            | sed -E 's/^[[:space:]]+BASE_IMAGE: *"?([^"]*)"?$/\1/')"
    if [[ "$got" == "$expected" ]]; then
        pass "prebuilt-$label (php-fpm BASE_IMAGE=$got)"
    else
        fail "prebuilt-$label (php-fpm BASE_IMAGE=$got, expected $expected)"
    fi
}

# ---- run all fixtures ----------------------------------------------------
for fixture in minimal full-stack mageos mageos-3 mageos-4 magento-249 valkey; do
    run_scenario "$fixture" || true
done

# ---- run every preset shipped under dockerimages/templates/ -------------
# Catches matrix drift: if someone updates the matrix in init.sh without
# bumping the preset (or vice versa), validation will die here.
if compgen -G "$TEMPLATES_DIR/*.env" > /dev/null; then
    for preset_file in "$TEMPLATES_DIR"/*.env; do
        run_preset "$(basename "$preset_file" .env)" || true
    done
else
    info "no presets in $TEMPLATES_DIR — skipping preset checks"
fi

# ---- prebuilt base image selection ---------------------------------------
# minimal.env runs PHP 8.3, so the expected tag is :8.3.
run_prebuilt_check "enabled" "registry.example/magento-php-fpm:8.3" \
    PREBUILT_IMAGES=yes PREBUILT_PHP_IMAGE=registry.example/magento-php-fpm || true
run_prebuilt_check "composer-pinned" "base" \
    PREBUILT_IMAGES=yes PREBUILT_PHP_IMAGE=registry.example/magento-php-fpm COMPOSER_VERSION=2.2 || true
run_prebuilt_check "n98-pinned" "base" \
    PREBUILT_IMAGES=yes PREBUILT_PHP_IMAGE=registry.example/magento-php-fpm N98_VERSION=9.5.1 || true

# ---- host ports ------------------------------------------------------------
# PUBLISH_PORTS=no must leave no service with a host port, =yes must bring
# them back. "no" only exists on Linux (elsewhere the renderer forces yes).
run_ports_check() {
    local value="$1" expected="$2" got
    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    if ! env PUBLISH_PORTS="$value" CONFIG_FILE="$FIXTURES_DIR/minimal.env" \
            bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
        fail "ports-$value (configure failed)"
        sed 's/^/    /' /tmp/smoke-configure.log
        return
    fi
    got="$(grep -c -E '^    ports:' compose.yaml || true)"
    if [[ "$expected" == "none" && "$got" -eq 0 ]] || [[ "$expected" == "some" && "$got" -gt 0 ]]; then
        pass "ports-$value ($got services publish host ports)"
    else
        fail "ports-$value ($got services publish host ports, expected $expected)"
    fi
}
hdr "host ports: PUBLISH_PORTS"
run_ports_check yes some
if [[ "$(uname -s)" == Linux* ]]; then
    run_ports_check no none
else
    info "PUBLISH_PORTS=no is Linux only - skipped on $(uname -s)"
fi

# ---- PUBLISH_PORTS=proxy ---------------------------------------------------
# The project leaves ports 80 and 443 to the router all projects share and
# joins its network under its domains; the other services get host ports of
# the project's own on 127.0.0.1 (20000 + DOCKER_SUBNET_BASE * 10 + n). It
# is the one mode besides "yes" that a host other than Linux keeps.
# full-stack.env has every optional service and extra domains.
hdr "host ports: PUBLISH_PORTS=proxy"
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
sed 's/^PUBLISH_PORTS=.*/PUBLISH_PORTS=proxy/' "$FIXTURES_DIR/full-stack.env" > /tmp/smoke-proxy.env
if ! CONFIG_FILE=/tmp/smoke-proxy.env bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
    fail "ports-proxy (configure failed)"
    sed 's/^/    /' /tmp/smoke-configure.log
elif [[ "$HAS_YAML" -eq 0 ]]; then
    info "pyyaml not available - structure of the proxy mode not checked"
elif python3 -c "
import yaml
d = yaml.safe_load(open('compose.yaml'))
env = dict(l.rstrip().split('=', 1) for l in open('.env') if '=' in l and not l.startswith('#'))
assert env['PUBLISH_PORTS'] == 'proxy', 'configure did not keep PUBLISH_PORTS=proxy'
svc = d['services']
first = 20000 + int(env['DOCKER_SUBNET_BASE']) * 10
want = {
    'db': [f'127.0.0.1:{first}:3306'],
    'phpmyadmin': [f'127.0.0.1:{first + 1}:80'],
    'mailpit': [f'127.0.0.1:{first + 3}:1025', f'127.0.0.1:{first + 2}:8025'],
    'varnish': [f'127.0.0.1:{first + 4}:80'],
    'rabbitmq': [f'127.0.0.1:{first + 6}:5672', f'127.0.0.1:{first + 5}:15672'],
    'nodejs': [f'127.0.0.1:{first + 7}:5173'],
}
got = {n: c['ports'] for n, c in svc.items() if 'ports' in c}
assert got == want, f'host ports are {got}, expected {want}'
domains = [env['SITE_HOST']] + [e.split(':')[0] for e in env['EXTRA_DOMAINS'].split(',') if e]
nets = svc['web']['networks']
assert set(nets) == {env['PROJECT_NAME'] + '-network', 'magento-router'}, f'web is on {sorted(nets)}'
for name, net in nets.items():
    assert net['aliases'] == domains, f'web carries {net.get(\"aliases\")} on {name}, expected {domains}'
assert d['networks']['magento-router'] == {'external': True}, 'the router network must be external'
assert svc['web']['labels']['bootstrap.port-base'] == env['DOCKER_SUBNET_BASE'], 'web does not carry the port base'
assert svc['php-fpm']['extra_hosts'] == ['host.docker.internal:host-gateway'], 'php-fpm must find the domains through the aliases of web'
" 2> /tmp/smoke-yaml.log; then
    pass "ports-proxy (web on the router network under its domains, no port 80 / 443, the other services on 127.0.0.1)"
    # Off Linux "no" turns into "yes", "proxy" stays.
    sed -i.bak 's/^HOST_OS=.*/HOST_OS=mac/' .env && rm -f .env.bak
    if bash dockerimages/bin/render-compose.sh > /tmp/smoke-configure.log 2>&1 \
       && grep -q '^  magento-router:' compose.yaml && grep -q '"127.0.0.1:20' compose.yaml \
       && ! grep -q 'ipv4_address\|"443:443"' compose.yaml; then
        pass "ports-proxy on a host that is not Linux (kept, without static addresses)"
    else
        fail "ports-proxy on a host that is not Linux (the render dropped it)"
    fi
    sed -i.bak 's/^PUBLISH_PORTS=.*/PUBLISH_PORTS=no/' .env && rm -f .env.bak
    if bash dockerimages/bin/render-compose.sh > /tmp/smoke-configure.log 2>&1 && grep -q '"443:443"' compose.yaml; then
        pass "ports-no on a host that is not Linux (ports are published instead)"
    else
        fail "ports-no on a host that is not Linux (expected the ports of PUBLISH_PORTS=yes)"
    fi
    sed -i.bak 's/^PUBLISH_PORTS=.*/PUBLISH_PORTS=maybe/' .env && rm -f .env.bak
    if ! bash dockerimages/bin/render-compose.sh > /tmp/smoke-configure.log 2>&1 \
       && grep -q "PUBLISH_PORTS in .env is 'maybe'" /tmp/smoke-configure.log; then
        pass "ports: an unknown PUBLISH_PORTS value stops the render"
    else
        fail "ports: PUBLISH_PORTS=maybe was accepted"
    fi
else
    fail "ports-proxy (compose.yaml is not what the proxy mode needs)"
    sed 's/^/    /' /tmp/smoke-yaml.log
fi

# `make configure` on a host that is not Linux (a stand-in for uname says
# so): "proxy" has to survive there, "no" has not.
mkdir -p /tmp/smoke-fake-bin
printf '#!/bin/sh\nif [ "$1" = "-s" ]; then echo Darwin; else exec /usr/bin/uname "$@"; fi\n' > /tmp/smoke-fake-bin/uname
chmod +x /tmp/smoke-fake-bin/uname
got=""
for value in proxy no; do
    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    env PATH="/tmp/smoke-fake-bin:$PATH" PUBLISH_PORTS="$value" CONFIG_FILE="$FIXTURES_DIR/minimal.env" \
        bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1 || true
    got+="$(grep -E '^(HOST_OS|PUBLISH_PORTS)=' .env 2>/dev/null | paste -sd' ' -); "
done
rm -rf /tmp/smoke-fake-bin
if [[ "$got" == "HOST_OS=mac PUBLISH_PORTS=proxy; HOST_OS=mac PUBLISH_PORTS=yes; " ]]; then
    pass "configure on a host that is not Linux keeps PUBLISH_PORTS=proxy and turns no into yes"
else
    fail "configure on a host that is not Linux (got: ${got})"
fi

# Full mode: the same project for real, behind the router. A router that is
# already there (yours) is used and left alone; one this test starts is
# removed again, with its network.
run_proxy_stack() {
    local router_was network_was first domains d got want out entry c t
    hdr "PUBLISH_PORTS=proxy: a project behind the shared router"
    if docker container inspect magento-router > /dev/null 2>&1; then router_was=1; else router_was=0; fi
    if docker network inspect magento-router > /dev/null 2>&1; then network_was=1; else network_was=0; fi
    if [[ "$router_was" -eq 0 ]] && { (exec 3<>/dev/tcp/127.0.0.1/443) 2>/dev/null || (exec 3<>/dev/tcp/127.0.0.1/80) 2>/dev/null; }; then
        info "port 80 or 443 of this machine is taken - the router cannot start here, skipped"
        return
    fi
    if [[ -e httpdocs/pub ]]; then
        info "httpdocs/pub exists - skipped"
        return
    fi
    rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
    docker compose -p smoketest down -v --remove-orphans 2>/dev/null || true
    if ! CONFIG_FILE=/tmp/smoke-proxy.env bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
        fail "proxy (configure failed)"
        return
    fi
    first=$(( 20000 + $(sed -n 's/^DOCKER_SUBNET_BASE=//p' .env) * 10 ))
    if ! make --no-print-directory up > /tmp/smoke-up.log 2>&1; then
        fail "proxy (make up failed)"
        tail -30 /tmp/smoke-up.log | sed 's/^/    /'
    else
        pass "proxy: make up starts the router and the project"
        mkdir httpdocs/pub
        printf '%s\n' '<?php echo "run=", $_SERVER["MAGE_RUN_CODE"] ?? "", "|", $_SERVER["MAGE_RUN_TYPE"] ?? "";' > httpdocs/pub/health_check.php
        # From this machine, through the router: HTTPS by the name in the
        # TLS hello, HTTP by the Host header.
        domains="smoketest.local"
        want="run=|"
        IFS=',' read -r -a entries <<< "$(sed -n 's/^EXTRA_DOMAINS=//p' .env)"
        for entry in "${entries[@]}"; do
            IFS=':' read -r d c t <<< "$entry"
            domains+=" $d"
            want+=" run=${c}|${c:+${t:-store}}"
        done
        got=""
        for d in $domains; do
            got+=" $(curl -sk --max-time 20 --resolve "${d}:443:127.0.0.1" "https://${d}/health_check.php" 2>/dev/null || true)"
        done
        if [[ "${got# }" == "$want" ]]; then
            pass "proxy: the router sends each domain to the project over HTTPS (${want})"
        else
            fail "proxy (HTTPS through the router: got '${got# }', expected '${want}')"
            docker logs --tail 10 magento-router 2>&1 | sed 's/^/    /'
        fi
        got="$(curl -s --max-time 20 --resolve "smoketest.local:80:127.0.0.1" "http://smoketest.local/health_check.php" 2>/dev/null || true)"
        out="$(curl -s --max-time 20 -o /dev/null -w '%{http_code}' -H 'Host: nobody-smoketest.test' http://127.0.0.1/ 2>/dev/null || true)"
        if [[ "$got" == "run=|" && "$out" == "502" ]]; then
            pass "proxy: HTTP reaches the project too, and a domain nobody carries gets a 502"
        else
            fail "proxy (HTTP through the router: got '${got}', and ${out} for an unknown domain)"
        fi
        rm -f httpdocs/pub/health_check.php
        rmdir httpdocs/pub
        # The other services: on ports of the project's own, as the banner says.
        got="$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$(( first + 2 ))/" 2>/dev/null || true)"
        if [[ "$got" == "200" ]] && grep -q "http://localhost:$(( first + 2 ))\$" /tmp/smoke-up.log \
           && [[ "$(docker inspect "$(docker compose ps -q web)" --format '{{len .HostConfig.PortBindings}}' 2>/dev/null)" == 0 ]]; then
            pass "proxy: Mailpit answers on localhost:$(( first + 2 )), the web container publishes no port"
        else
            fail "proxy (Mailpit on :$(( first + 2 )) answers '${got}', or the banner / the web ports are wrong)"
        fi
        if out="$(make --no-print-directory router 2>&1)" && grep -q 'smoketest-web-1' <<< "$out" \
           && ! make --no-print-directory router-down > /dev/null 2>&1; then
            pass "proxy: make router lists the project, make router-down refuses while it runs"
        else
            fail "proxy (make router: '${out}', or make router-down removed a router in use)"
        fi
    fi
    docker compose down -v --remove-orphans > /dev/null 2>&1 || true
    if [[ "$router_was" -eq 0 ]]; then
        if make --no-print-directory router-down > /dev/null 2>&1 && ! docker container inspect magento-router > /dev/null 2>&1; then
            pass "proxy: make router-down removes the router once nothing runs behind it"
        else
            fail "proxy (make router-down left the router behind)"
            docker rm -f magento-router > /dev/null 2>&1 || true
        fi
        [[ "$network_was" -eq 1 ]] || docker network rm magento-router > /dev/null 2>&1 || true
    fi
}
if [[ "$MODE" == "--full" && "$HAS_DOCKER" -eq 1 ]]; then
    run_proxy_stack || true
fi

# ---- re-configure over an existing .env ----------------------------------
# `make configure` on a checkout that already has a .env must re-derive the
# cache / Varnish / Composer tags from the matrix instead of inheriting the
# ones of the previous stack (the Makefile includes and exports .env).
# mageos.env selects Valkey 8.1 + Varnish 7.7, magento-249.env needs 9 + 8.
hdr "reconfigure: matrix-derived keys follow the new release"
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
if make --no-print-directory configure FILE="$FIXTURES_DIR/mageos.env" > /tmp/smoke-configure.log 2>&1 \
   && make --no-print-directory configure FILE="$FIXTURES_DIR/magento-249.env" > /tmp/smoke-configure.log 2>&1; then
    got="$(grep -E '^(VALKEY_VERSION|VARNISH_VERSION)=' .env | paste -sd' ' -)"
    if [[ "$got" == "VALKEY_VERSION=9 VARNISH_VERSION=8" ]]; then
        pass "reconfigure ($got)"
    else
        fail "reconfigure (got $got, expected VALKEY_VERSION=9 VARNISH_VERSION=8)"
    fi
else
    fail "reconfigure (configure failed)"
    sed 's/^/    /' /tmp/smoke-configure.log
fi

# ---- extra domains: a malformed value stops the render --------------------
# render-compose.sh is the step every change of .env goes through, so it is
# the one that checks EXTRA_DOMAINS (domain[:code[:store|website]], ...).
hdr "extra domains: malformed values"
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
if CONFIG_FILE="$FIXTURES_DIR/minimal.env" bash dockerimages/bin/init.sh > /tmp/smoke-configure.log 2>&1; then
    refused=""
    for value in "shop.test:german:group" "Shop.test:german" "a.test:x,a.test:y" "smoketest.local:x"; do
        sed -i.bak "s/^EXTRA_DOMAINS=.*/EXTRA_DOMAINS=${value}/" .env && rm -f .env.bak
        if make --no-print-directory rebuild-config > /tmp/smoke-extra.log 2>&1 \
           || ! grep -q 'EXTRA_DOMAINS in .env' /tmp/smoke-extra.log; then
            refused+="'${value}' "
        fi
    done
    sed -i.bak "s/^EXTRA_DOMAINS=.*/EXTRA_DOMAINS=shop.test:german,alias.test/" .env && rm -f .env.bak
    if [[ -z "$refused" ]] && make --no-print-directory rebuild-config > /tmp/smoke-extra.log 2>&1 \
       && grep -q '"alias.test:' compose.yaml; then
        pass "extra domains: four malformed values are refused with a reason, a valid one renders"
    else
        fail "extra domains (not refused: ${refused:-none}; or the valid value did not render)"
        tail -n 4 /tmp/smoke-extra.log | sed 's/^/    /'
    fi
else
    fail "extra domains (configure failed)"
    sed 's/^/    /' /tmp/smoke-configure.log
fi

# ---- make doctor in a checkout that is not configured ---------------------
hdr "make doctor: no configuration"
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
doctor_out="$(make --no-print-directory doctor 2>&1)" && doctor_rc=0 || doctor_rc=$?
if [[ "$doctor_rc" -ne 0 ]] && grep -q '^✗ configuration' <<<"$doctor_out" && grep -q 'make configure' <<<"$doctor_out"; then
    pass "make doctor names the first step (make configure) and fails"
else
    fail "make doctor without a configuration (exit code $doctor_rc)"
    head -n 8 <<<"$doctor_out" | sed 's/^/    /'
fi

# ---- make new: order of the steps, and what it refuses --------------------
# `make new` is a sequence of other targets. Docker Compose is replaced by a
# recorder here (DC=...), so the order is checked in seconds without
# starting anything; the real run is `make test-e2e NEW=1`.
hdr "make new: steps in order, refusals"
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"
if [[ -n "$(find httpdocs -mindepth 1 -maxdepth 1 ! -name .gitkeep -print -quit 2>/dev/null)" ]]; then
    info "httpdocs/ is not empty - make new checks skipped"
elif ! command -v docker >/dev/null 2>&1; then
    info "docker not found (make up creates the Composer cache volume) - make new checks skipped"
else
    DC_REC=/tmp/smoke-dc-recorder.sh
    DC_CALLS=/tmp/smoke-dc-calls.log
    printf '#!/usr/bin/env bash\necho "$*" >> %s\n' "$DC_CALLS" > "$DC_REC"
    chmod +x "$DC_REC"
    : > "$DC_CALLS"
    if make --no-print-directory new PRESET=mageos-latest PROJECT_NAME=smoketest DOMAIN=smoketest.local \
            USE_NODE=no SAMPLE_DATA=yes DC="$DC_REC" > /tmp/smoke-new.log 2>&1; then
        order="$(awk '$1 == "up" { print "up" }
                      /create-project\.sh$/ { print "create-project" }
                      /install\.sh$/ { print "install" }
                      /sample-data\.sh$/ && !/ test -x / { print "sample-data" }' "$DC_CALLS" | paste -sd' ' -)"
        if [[ "$order" == "up create-project install sample-data" ]] \
           && grep -q '^FLAVOUR=mageos$' .env && grep -q '^SITE_HOST=smoketest.local$' .env \
           && grep -q 'https://smoketest.local/' /tmp/smoke-new.log \
           && grep -q 'make sethostip' /tmp/smoke-new.log; then
            pass "make new: configure, then $order, then the make sethostip hint"
        else
            fail "make new (steps: '$order', expected 'up create-project install sample-data' and the closing hint)"
            tail -n 12 /tmp/smoke-new.log | sed 's/^/    /'
        fi
    else
        fail "make new (stopped)"
        tail -n 12 /tmp/smoke-new.log | sed 's/^/    /'
    fi

    # Over an existing configuration a preset is refused, not ignored.
    : > "$DC_CALLS"
    if ! make --no-print-directory new PRESET=magento-latest DC="$DC_REC" > /tmp/smoke-new.log 2>&1 \
       && grep -q 'already configured' /tmp/smoke-new.log && [[ ! -s "$DC_CALLS" ]] \
       && grep -q '^FLAVOUR=mageos$' .env; then
        pass "make new PRESET=... refuses a checkout that is already configured"
    else
        fail "make new PRESET=... over an existing .env was not refused"
        tail -n 6 /tmp/smoke-new.log | sed 's/^/    /'
    fi

    # Nothing is started over an httpdocs/ that holds something.
    touch httpdocs/smoke-leftover.txt
    if ! make --no-print-directory new DC="$DC_REC" > /tmp/smoke-new.log 2>&1 \
       && grep -q 'httpdocs/ is not empty' /tmp/smoke-new.log && [[ ! -s "$DC_CALLS" ]]; then
        pass "make new refuses an httpdocs/ that is not empty"
    else
        fail "make new did not refuse an httpdocs/ that is not empty"
        tail -n 6 /tmp/smoke-new.log | sed 's/^/    /'
    fi
    rm -f httpdocs/smoke-leftover.txt "$DC_REC" "$DC_CALLS"
fi

# ---- final cleanup -------------------------------------------------------
rm -f "$REPO_ROOT/.env" "$REPO_ROOT/compose.yaml"

# ---- summary -------------------------------------------------------------
hdr "summary"
printf "${GREEN}passed:${RESET} %d   ${RED}failed:${RESET} %d\n" "$PASSED" "$FAILED"

if [[ $FAILED -gt 0 ]]; then
    printf "\nfailed scenarios:\n"
    for name in "${FAILED_NAMES[@]}"; do
        printf "  - %s\n" "$name"
    done
    exit 1
fi
exit 0
