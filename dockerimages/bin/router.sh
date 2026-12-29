#!/usr/bin/env bash
# =====================================================================
# The router of PUBLISH_PORTS=proxy: one small nginx container per machine,
# shared by every project that runs in that mode. It is what lets several
# projects answer on ports 80 and 443 where the host cannot reach container
# IPs (macOS, Windows, WSL).
#
#   router.sh ensure   `make up` / `make start`: create the network and the
#                      router when they are missing, start it when stopped
#   router.sh status   `make router`: is it running, who is connected
#   router.sh down     `make router-down`: remove it, which frees ports 80
#                      and 443 (refused while a project behind it runs)
#
# The router listens on 127.0.0.1 only and passes each connection to the
# container that carries the requested name as an alias on the network
# "magento-router": see dockerimages/config/router/nginx.conf. Its
# configuration is copied into the container, so it does not depend on the
# checkout that started it.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NAME="magento-router"          # the container and the network
IMAGE="nginx:1.30-alpine"      # the base of the web image, so already there
CONF="${REPO_ROOT}/dockerimages/config/router/nginx.conf"
# Raise it when nginx.conf or the way the container is created changes:
# `ensure` replaces a router with a lower number and leaves a higher one,
# started from a newer checkout, alone.
VERSION=1
BIND="127.0.0.1"

say() { printf '>> %s\n' "$*"; }
ok()  { printf '✓  %s\n' "$*"; }
die() { printf '✗  %s\n' "$*" >&2; exit 1; }

# running | stopped | "" (no such container)
state() {
    case "$(docker container inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || true)" in
        true)  echo running ;;
        false) echo stopped ;;
        *)     echo "" ;;
    esac
}

# The containers on the network, without the router itself.
users() {
    docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$NAME" 2>/dev/null \
        | tr ' ' '\n' | grep -vx "$NAME" | grep . | sort | paste -sd' ' - || true
}

# The line of Docker's answer that names the port, shortened.
docker_reason() {
    { grep -m1 -iE 'bind|port|address' <<<"$1" || head -n 1 <<<"$1"; } | sed -E 's/^.*(failed to bind|Bind for|Ports are not available)/\1/' | cut -c1-200
}

port_trouble() {
    cat >&2 <<HINT
✗  the router could not start: it needs ports 80 and 443 on ${BIND}.
   $1

   A project that publishes its ports (PUBLISH_PORTS=yes) holds them while
   it runs: stop it ('make stop' in its folder) or switch it to
   PUBLISH_PORTS=proxy as well. A web server on this machine does the same.
HINT
    exit 1
}

create() {
    local out
    docker create --name "$NAME" --network "$NAME" \
        --label "bootstrap.router-version=${VERSION}" \
        -p "${BIND}:80:80" -p "${BIND}:443:443" "$IMAGE" >/dev/null
    docker cp "$CONF" "${NAME}:/etc/nginx/nginx.conf" >/dev/null
    if ! out="$(docker start "$NAME" 2>&1)"; then
        docker rm -f "$NAME" >/dev/null 2>&1 || true
        port_trouble "$(docker_reason "$out")"
    fi
    ok "router started on ${BIND}:80 and :443 (shared by every project with PUBLISH_PORTS=proxy)"
}

# What the router cannot sort out by itself, checked before a project
# starts behind it. Both need the project's .env, which the Makefile exports;
# without it (the script called by hand) there is nothing to check.
check_project() {
    local own="${COMPOSE_PROJECT_NAME:-}" base="${DOCKER_SUBNET_BASE:-}"
    local others other free advice entry domain line extra="${EXTRA_DOMAINS:-}"
    [[ -n "$own" ]] || return 0

    # Host ports are 20000 + DOCKER_SUBNET_BASE * 10 + n: another project
    # with the same number wants the same ports.
    if [[ -n "$base" ]]; then
        others="$(docker ps -a --filter label=bootstrap.port-base \
            --format '{{.Label "com.docker.compose.project"}} {{.Label "bootstrap.port-base"}}' 2>/dev/null \
            | awk -v own="$own" '$1 != own' || true)"
        other="$(awk -v base="$base" '$2 == base { print $1; exit }' <<<"$others")"
        if [[ -n "$other" ]]; then
            if [[ "$(uname -s)" == Linux* ]]; then
                advice="Set another DOCKER_SUBNET_BASE in .env ('make subnets' lists the subnets in use)"
            else
                free=5
                while grep -q " ${free}\$" <<<"$others"; do free=$(( free + 5 )); done
                advice="Set DOCKER_SUBNET_BASE=${free} in .env"
            fi
            die "DOCKER_SUBNET_BASE=${base} is also the number of the project '${other}', and with PUBLISH_PORTS=proxy it sets the host ports. ${advice}, then: make rebuild-config && make up"
        fi
    fi

    # The router finds a project by its domain, so a domain belongs to one
    # running project.
    others="$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$NAME" 2>/dev/null || true)"
    [[ -n "${others// /}" ]] || return 0
    # shellcheck disable=SC2086
    others="$(docker inspect -f "{{with index .Config.Labels \"com.docker.compose.project\"}}{{.}}{{else}}{{\$.Name}}{{end}} {{range (index .NetworkSettings.Networks \"${NAME}\").Aliases}}{{.}} {{end}}" $others 2>/dev/null \
        | sed 's#^/##' | awk -v own="$own" 'NF > 1 && $1 != own' || true)"
    for entry in "${SITE_HOST:-}" ${extra//,/ }; do
        domain="${entry%%:*}"
        [[ -n "$domain" ]] || continue
        line="$(grep -m1 -F " ${domain} " <<<"${others} " || true)"
        if [[ -n "$line" ]]; then
            die "the domain ${domain} is already served by the running project '${line%% *}', and the router finds a project by its domain. Stop that one ('make stop' in its folder) or give this project another domain (make setdomain DOMAIN=<name>, or EXTRA_DOMAINS in .env)"
        fi
    done
}

cmd_ensure() {
    check_project
    docker network inspect "$NAME" >/dev/null 2>&1 || docker network create "$NAME" >/dev/null
    local now version out
    now="$(state)"
    if [[ -n "$now" ]]; then
        version="$(docker container inspect -f '{{index .Config.Labels "bootstrap.router-version"}}' "$NAME" 2>/dev/null || true)"
        if [[ ! "$version" =~ ^[0-9]+$ || "$version" -lt "$VERSION" ]]; then
            say "replacing the router of an older checkout"
            docker rm -f "$NAME" >/dev/null
            now=""
        fi
    fi
    if [[ -z "$now" ]]; then
        create
    elif [[ "$now" == "stopped" ]]; then
        out="$(docker start "$NAME" 2>&1)" || port_trouble "$(docker_reason "$out")"
    else
        return 0
    fi
    # nginx leaves at once when it cannot read its configuration.
    sleep 1
    if [[ "$(state)" != "running" ]]; then
        docker logs --tail 5 "$NAME" >&2 2>&1 || true
        die "the router stopped right after its start (its last lines are above)"
    fi
}

cmd_status() {
    local now behind
    now="$(state)"
    if [[ "$now" == "running" ]]; then
        behind="$(users)"
        echo "router: running, $(docker port "$NAME" | paste -sd' ' - | sed 's/ -> / on /g')"
        echo "behind it: ${behind:-no running project}"
    elif [[ "$now" == "stopped" ]]; then
        echo "router: stopped ('make up' in a project with PUBLISH_PORTS=proxy starts it)"
    else
        echo "router: none on this machine ('make up' in a project with PUBLISH_PORTS=proxy creates it)"
    fi
}

cmd_down() {
    local behind
    if [[ -z "$(state)" ]]; then
        echo "router: none on this machine"
        return 0
    fi
    behind="$(users)"
    if [[ -n "$behind" ]]; then
        die "the router is in use by: ${behind}. Stop those projects first ('make stop' in their folders)."
    fi
    docker rm -f "$NAME" >/dev/null
    ok "router removed: ports 80 and 443 are free. The next 'make up' of a project with PUBLISH_PORTS=proxy starts it again."
}

command -v docker >/dev/null 2>&1 || die "docker is required"
case "${1:-}" in
    ensure) cmd_ensure ;;
    status) cmd_status ;;
    down)   cmd_down ;;
    *)      die "usage: ${0##*/} ensure | status | down" ;;
esac
