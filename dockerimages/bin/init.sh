#!/usr/bin/env bash
# =====================================================================
# Magento / MageOS Docker Bootstrap — interactive initializer
# =====================================================================
# Generates compose.yaml + .env tailored to the chosen Magento version,
# PHP, database, search and (optional) Varnish + Node.js.
#
# OS detection: on macOS we drop static IPv4 assignments (Docker Desktop
# does not honour `ipv4_address` reliably on Mac) and rely on
# service-name DNS + extra_hosts. On Linux we keep static IPs.
# =====================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEMPLATES_DIR="${REPO_ROOT}/dockerimages/templates"
ENV_FILE="${REPO_ROOT}/.env"
COMPOSE_FILE="${REPO_ROOT}/compose.yaml"

# ---------- colours ------------------------------------------------------
# Use tput to query the terminal's terminfo database for actual escape
# sequences. Returns real ESC bytes (not the literal string "\033"), so
# the variables work consistently in `cat <<EOF` heredocs, `printf`,
# `echo`, anywhere — without depending on shell-specific quoting rules
# or whether the consumer interprets backslash escapes.
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
    C_BOLD="$(tput bold)"
    C_DIM="$(tput dim)"
    C_GREEN="$(tput setaf 2)"
    C_YELLOW="$(tput setaf 3)"
    C_BLUE="$(tput setaf 4)"
    C_RED="$(tput setaf 1)"
    C_RESET="$(tput sgr0)"
else
    C_BOLD=''; C_DIM=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_RED=''; C_RESET=''
fi

say()  { printf "${C_BLUE}>>${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}✓${C_RESET}  %s\n" "$*"; }
warn() { printf "${C_YELLOW}!${C_RESET}  %s\n" "$*"; }
die()  { printf "${C_RED}✗${C_RESET}  %s\n" "$*" >&2; exit 1; }

# ---------- OS detection -------------------------------------------------
detect_os() {
    case "$(uname -s)" in
        Darwin*) echo "mac" ;;
        Linux*)  echo "linux" ;;
        MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
        *)       echo "unknown" ;;
    esac
}
HOST_OS="$(detect_os)"

# ---------- host identity ----------------------------------------------
# www-data (php-fpm), nginx (web) and node (nodejs) are remapped at image
# build time to the UID/GID of the user running `make configure`, so files
# under httpdocs/ carry the same owner inside and outside the containers
# (no more "written by 1000, owned by 1001" mess). HOST_UID / HOST_GID env
# vars win when set (CI, FILE= configs). Fallbacks to 1000:1000:
#   - running as root (uid 0): never map the container user onto root
#   - Windows hosts (Git Bash ids are huge and NTFS mounts ignore uid)
# macOS is mapped like Linux; the usual 501:20 works because the images
# use non-unique ids (groupmod/usermod -o), so gid 20 colliding with
# Debian's dialout group is harmless.
detect_host_ids() {
    local uid gid
    uid="${HOST_UID:-$(id -u)}"
    gid="${HOST_GID:-$(id -g)}"
    if [[ "$HOST_OS" == "windows" || "$uid" -eq 0 ]]; then
        uid=1000; gid=1000
    elif [[ "$gid" -eq 0 ]]; then
        gid="$uid"
    fi
    HOST_UID="$uid"; HOST_GID="$gid"
}
detect_host_ids

# ---------- subnet detection (Linux only) -------------------------------
# We always use 10.10.X.0/24 — only the third octet (X) varies. Container
# IPs are derived as <X>.2 = db, .3 = redis, .4 = web, .5 = php-fpm, etc.
# This keeps the layout predictable across projects.
#
# Candidates: 10.10.5, .10, .15, … .250  (step of 5 → 50 slots, plenty
# even for setups with many parallel projects).
SUBNET_CANDIDATES=()
for i in $(seq 5 5 250); do SUBNET_CANDIDATES+=("$i"); done

# Returns 0 if subnet 10.10.X.0/24 collides with any existing Docker network
# OR with a route on the host. Returns 1 if it looks free.
subnet_in_use() {
    local third="$1"
    local needle="10.10.${third}."

    # Check Docker bridge networks
    if command -v docker >/dev/null 2>&1; then
        local used
        used="$(docker network ls -q 2>/dev/null \
                  | xargs -r docker network inspect 2>/dev/null \
                  | grep -oE '"Subnet": *"[^"]+"' \
                  | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' || true)"
        if grep -q "^${needle}" <<<"$used"; then return 0; fi
    fi

    # Check host routes (catches VPNs, physical LAN, etc.). Process
    # substitution, not a pipe: under pipefail `grep -q` can exit before
    # `ip route` finishes writing, and the resulting SIGPIPE would turn a
    # match into "subnet free".
    if command -v ip >/dev/null 2>&1; then
        if grep -q "^${needle}0/24" < <(ip route 2>/dev/null); then return 0; fi
    fi

    return 1
}

pick_subnet() {
    # Only meaningful on Linux — Mac/Windows don't use static IPs.
    if [[ "$HOST_OS" != "linux" ]]; then
        echo "5"  # placeholder, won't be written into compose
        return
    fi

    # If docker isn't installed yet, just return the first candidate.
    if ! command -v docker >/dev/null 2>&1; then
        echo "5"; return
    fi

    for third in "${SUBNET_CANDIDATES[@]}"; do
        if ! subnet_in_use "$third"; then
            echo "$third"
            return
        fi
    done

    # Everything in our preferred range is taken — fall back to .5 with
    # a warning. The user can edit DOCKER_SUBNET_BASE in .env and re-render.
    warn "all 10.10.{5..250} subnets are in use — defaulting to 10.10.5."
    warn "edit DOCKER_SUBNET_BASE in .env if you hit a conflict."
    echo "5"
}

# ---------- compatibility matrix ----------------------------------------
# Format per Magento version (pipe-separated key=value pairs):
#   php                       : space-separated PHP candidates
#   recommended (PHP)         : sensible default
#   mariadb / mysql           : compatible DB tags. `mysql=` may be absent
#                               when Adobe no longer certifies any MySQL
#                               version for that release (2.4.6, 2.4.7 on
#                               on-prem after MySQL 8.0 EOS - 30 Apr 2026).
#   opensearch                : space-separated OpenSearch versions (uses
#                               opensearchproject/opensearch images)
#   opensearch_recommended    : default OpenSearch version
#   composer                  : tag of the official composer image baked
#                               into php-fpm (composer:TAG). "2" tracks the
#                               latest 2.x: security fixes only land on the
#                               newest minor (and the 2.2 LTS), so a pinned
#                               minor goes stale as soon as the next one
#                               ships. Becomes COMPOSER_VERSION in .env.
#   redis                     : Redis tag for redis:TAG-alpine.
#                               Absent on 2.4.9 - Adobe drops Redis support
#                               entirely there in favour of Valkey.
#   valkey                    : Valkey tag for valkey/valkey:TAG-alpine.
#                               Adobe added Valkey to the certified matrix
#                               from 2.4.6-p11 / 2.4.7-p5 / 2.4.8 / 2.4.9
#                               (Redis 7.2 EOS + license change).
#   valkey_recommended        : default Valkey tag - used when CACHE_ENGINE
#                               is unset / "valkey"
#   varnish                   : Varnish tag
#
# Sources: Adobe Commerce system-requirements (experienceleague.adobe.com)
# and MageOS upstream (mage-os.org).
# ------------------------------------------------------------------------
# Cache engine (Redis vs Valkey) is exposed as an interactive choice in the
# wizard when both are listed in the spec. Default is `valkey` because Adobe
# has stopped certifying Redis on every current patch (Valkey 8/8.1/9 is the
# new baseline). Redis stays selectable for installations that still pin to
# a pre-Valkey patch level (e.g. 2.4.6 baseline through 2.4.6-p10) - users
# can switch back via CACHE_ENGINE=redis in .env.
# ------------------------------------------------------------------------
# OpenSearch / Varnish ranges follow Adobe's per-patch tables (checked
# against the on-prem system-requirements page on 2026-12-28, unchanged
# since August):
#   - 2.4.6-p15: OS 2.19/3, Varnish 8
#   - 2.4.7-p10: OS 2.19/3, Varnish 8
#   - 2.4.8-p5:  OS 3,      Varnish 8 (2.19 kept here for p4 and earlier)
#   - 2.4.9:     OS 3 only, Varnish 8
# Adobe lists OpenSearch by major version only and recommends "the latest
# minor release", so each entry offers the first 3.x tag (3.0.0, kept so
# existing .env files keep validating) and the current latest (3.10.1).
# The analysis-icu / analysis-phonetic plugins Magento needs are baked in
# by dockerimages/config/opensearch/Dockerfile (build layer over the
# official image, version taken from OPENSEARCH_VERSION).
# ------------------------------------------------------------------------
# Adobe no longer ships a -pN composer release between the annual May drop:
# since mid-2026 security fixes arrive as monthly isolated patch zips on top
# of the latest -pN. The matrix keys therefore stay 2.4.6 .. 2.4.9 and each
# row tracks the current -pN table (2.4.6-p15, 2.4.7-p10, 2.4.8-p5, 2.4.9).
# ------------------------------------------------------------------------
# 2.4.9 (released 12 May 2026) significantly tightens supported versions:
# PHP 8.5 certified, 8.4 upgrade-only (8.2 / 8.3 dropped), MariaDB 12.3 on
# the on-prem table (11.8 still on the Cloud table, kept here), MySQL 8.4
# only, OpenSearch 3.x only, Valkey 9 only (no Redis).
# ------------------------------------------------------------------------
# 2.4.6 left regular support on 11 Aug 2026 (extended support to 31 Aug
# 2027). It stays for projects that cannot move yet. Note the php:8.1
# Docker image is frozen at 8.1.34 (PHP 8.1 is EOL) and n98-magerun2 10.x
# needs PHP 8.2+, so the php-fpm Dockerfile pins n98 9.5.1 on PHP 8.1.
declare -A MAGENTO_VERSIONS=(
    [2.4.6]="php=8.1 8.2|recommended=8.2|mariadb=10.11|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=2.19.9|composer=2|redis=7.0|valkey=8.1|valkey_recommended=8.1|varnish=8"
    [2.4.7]="php=8.2 8.3|recommended=8.3|mariadb=10.11 11.8|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=2.19.9|composer=2|redis=7.2|valkey=8.1|valkey_recommended=8.1|varnish=8"
    [2.4.8]="php=8.3 8.4|recommended=8.4|mariadb=11.4 11.8|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=7.4|valkey=8.1|valkey_recommended=8.1|varnish=8"
    [2.4.9]="php=8.4 8.5|recommended=8.5|mariadb=11.8 12.3|mysql=8.4|opensearch=3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|valkey=9|valkey_recommended=9|varnish=8"
)

# MageOS is API-compatible with Magento Open Source - same matrix shape.
# MageOS versions track Magento upstream:
#   - 4.x (4.0.0, 30 Oct 2026) is a MageOS-only feature major on the same
#     Magento 2.4.9 base as 3.6.0 (Mago AI assistant, SEO/AEO/FAQ modules,
#     passkey login, product feeds, all off by default). Upstream states
#     "no infrastructure changes": PHP 8.3-8.5, same ext-* list, same DB /
#     search / cache / Varnish requirements as 3.x, so it shares the spec.
#     4.1.0 (1 Dec 2026) and 4.2.0 (14 Dec 2026) are maintenance releases
#     with no change to the requirements. 4.2.0 moves to predis 3 and is
#     the only release in this file that Composer 2.9+ installs without
#     an advisory override (see docs/INSTALL.md).
#   - 3.x (3.0.0 .. 3.6.0, May-Oct 2026) is the rebuild of Magento 2.4.9.
#     3.1.0+ fold in Adobe's monthly isolated patches; 3.5.0 carries the
#     APSB26-146 hotfix, 3.6.0 the APSB26-153 one. The certified stack did
#     not change across 3.x, so every 3.x key shares one spec.
#   - 2.3.0 is the final 2.x release (Magento 2.4.8-p5); the 2.2.x line
#     tracks 2.4.8-p4, and 2.1 / 2.0 track 2.4.8-p3.
# MageOS patches only the latest release: with 4.0.0 the whole 3.x line
# reached end of life, and 4.2.0 did the same to 4.0.0 / 4.1.0. The older
# rows stay for projects pinned to them.
# The compatibility matrix below mirrors the official MageOS one at
# https://mage-os.org/get-started/system-requirements/ (3.x / 4.x: PHP
# 8.3-8.5 with upstream CI on 8.4, MariaDB 11.4+ with 12.3 recommended,
# MySQL 8.4, OpenSearch 2/3 with 3 recommended, Valkey 8 recommended with
# Redis 7.2+ still allowed, Varnish 7.7, Composer 2.10.2 on the page while
# upstream CI runs the current 2.11.x). Varnish stays
# 7.7 across MageOS (upstream has not certified 8). The 2.x rows keep PHP
# 8.3-8.4 (8.2 dropped from the MageOS docs in May 2026) and MySQL 8.4 only.
declare -A MAGEOS_VERSIONS=(
    [4.2.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [4.1.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [4.0.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.6.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.5.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.4.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.3.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.2.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.1.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [3.0.0]="php=8.3 8.4 8.5|recommended=8.4|mariadb=11.4 11.8 12.3|mysql=8.4|opensearch=2.19.9 3.0.0 3.10.1|opensearch_recommended=3.10.1|composer=2|redis=8.2|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [2.3.0]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4 11.8|mysql=8.4|opensearch=2.19.9 3.0.0|opensearch_recommended=3.0.0|composer=2|redis=7.4|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [2.2.2]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4 11.8|mysql=8.4|opensearch=2.19.9 3.0.0|opensearch_recommended=3.0.0|composer=2|redis=7.4|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [2.2.1]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4 11.8|mysql=8.4|opensearch=2.19.9 3.0.0|opensearch_recommended=3.0.0|composer=2|redis=7.4|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [2.2.0]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4 11.8|mysql=8.4|opensearch=2.19.9 3.0.0|opensearch_recommended=3.0.0|composer=2|redis=7.4|valkey=8.1|valkey_recommended=8.1|varnish=7.7"
    [2.1.0]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4|mysql=8.4|opensearch=2.19.9|opensearch_recommended=2.19.9|composer=2|redis=7.4|valkey=8.0|valkey_recommended=8.0|varnish=7.6"
    [2.0.0]="php=8.3 8.4|recommended=8.4|mariadb=10.6 10.11 11.4|mysql=8.4|opensearch=2.19.9|opensearch_recommended=2.19.9|composer=2|redis=7.4|valkey=8.0|valkey_recommended=8.0|varnish=7.6"
)

# Helper: parse "k1=v1|k2=v2" into associative array `OUT`
parse_kv() {
    local input="$1"; local -n out_ref=$2
    out_ref=()
    local IFS='|'; local -a pairs=( $input )
    for pair in "${pairs[@]}"; do
        out_ref["${pair%%=*}"]="${pair#*=}"
    done
}

# Helper: interactive numbered choice. Echoes selected value to stdout.
choose() {
    local prompt="$1"; shift
    local -a opts=("$@")
    local i=1
    printf "${C_BOLD}%s${C_RESET}\n" "$prompt" >&2
    for o in "${opts[@]}"; do
        printf "  ${C_DIM}%d)${C_RESET} %s\n" "$i" "$o" >&2
        ((i++))
    done
    while true; do
        printf "  → choose [1-${#opts[@]}]: " >&2
        read -r reply
        if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= ${#opts[@]} )); then
            echo "${opts[$((reply-1))]}"
            return
        fi
        warn "invalid choice"
    done
}

ask() {
    local prompt="$1"; local default="${2:-}"
    if [[ -n "$default" ]]; then
        printf "${C_BOLD}%s${C_RESET} ${C_DIM}[%s]${C_RESET}: " "$prompt" "$default" >&2
    else
        printf "${C_BOLD}%s${C_RESET}: " "$prompt" >&2
    fi
    read -r reply
    echo "${reply:-$default}"
}

ask_yn() {
    local prompt="$1"; local default="${2:-n}"
    local hint
    [[ "$default" == "y" ]] && hint="Y/n" || hint="y/N"
    while true; do
        printf "${C_BOLD}%s${C_RESET} ${C_DIM}[%s]${C_RESET}: " "$prompt" "$hint" >&2
        read -r reply
        reply="${reply:-$default}"
        case "$reply" in
            [Yy]*) echo "yes"; return ;;
            [Nn]*) echo "no";  return ;;
        esac
    done
}

# ---------- preset helpers ----------------------------------------------
# Presets are stack-only .env fragments shipped under dockerimages/templates.
# Each carries a leading `# Description: …` line that the wizard renders in
# the menu. PROJECT_NAME / SITE_HOST / USE_NODE are NEVER baked into a
# preset — they're per-project and collected from the wizard (or from env
# vars supplied on the command line).
list_presets() {
    local f n d
    if ! compgen -G "${TEMPLATES_DIR}/*.env" > /dev/null; then
        printf "(no presets found in %s)\n" "$TEMPLATES_DIR"
        return
    fi
    printf "${C_BOLD}Available presets:${C_RESET}\n"
    for f in "${TEMPLATES_DIR}"/*.env; do
        n="$(basename "$f" .env)"
        d="$(grep -m1 '^# Description:' "$f" | sed 's/^# Description: *//')"
        printf "  ${C_GREEN}%-20s${C_RESET} %s\n" "$n" "$d"
    done
}

# Early bail-out for `make presets`: prints the list and exits. No banner,
# no OS detection, no side effects — just the list.
if [[ "${1:-}" == "--list-presets" ]]; then
    list_presets
    exit 0
fi

# `make check-matrix` compares these with what upstream publishes: one
# line per release, "<flavour> <release> <php versions>".
if [[ "${1:-}" == "--dump-matrix" ]]; then
    for release in "${!MAGENTO_VERSIONS[@]}"; do
        spec="${MAGENTO_VERSIONS[$release]#php=}"
        printf 'magento %s %s\n' "$release" "${spec%%|*}"
    done
    for release in "${!MAGEOS_VERSIONS[@]}"; do
        spec="${MAGEOS_VERSIONS[$release]#php=}"
        printf 'mageos %s %s\n' "$release" "${spec%%|*}"
    done
    exit 0
fi

# =====================================================================
# Banner
# =====================================================================
cat <<EOF

${C_BOLD}╔══════════════════════════════════════════════════════╗
║   Magento / MageOS Docker Bootstrap — make configure ║
╚══════════════════════════════════════════════════════╝${C_RESET}
${C_DIM}                               by Sergiu Ro. · ropot.dev${C_RESET}

Detected host OS: ${C_GREEN}${HOST_OS}${C_RESET}
EOF

if [[ "$HOST_OS" == "mac" ]]; then
    say "macOS detected → static container IPs will be SKIPPED (Docker Desktop limitation)."
    SUBNET_BASE="5"  # not used, but keeps .env consistent
elif [[ "$HOST_OS" == "linux" ]]; then
    SUBNET_BASE=$(pick_subnet)
    if [[ "$SUBNET_BASE" == "5" ]]; then
        say "Linux detected → using subnet ${C_GREEN}10.10.${SUBNET_BASE}.0/24${C_RESET} (first free slot)."
    else
        say "Linux detected → picked free subnet ${C_GREEN}10.10.${SUBNET_BASE}.0/24${C_RESET} (earlier slots taken)."
    fi
else
    warn "Unknown / Windows host: falling back to extra_hosts (no static IPs)."
    SUBNET_BASE="5"
fi
echo

# =====================================================================
# Preset dispatcher (Quick / Custom + PRESET= bypass)
# =====================================================================
# Two new entry points sit in front of the existing interactive flow and
# the FILE= non-interactive path:
#
#   1. PRESET=name (env var or `make configure PRESET=name`) — loads
#      dockerimages/templates/<name>.env, asks only project name + Node
#      (unless they're also supplied via env), then reuses the existing
#      CONFIG_FILE validation path below.
#   2. No flags + TTY — shows a "Quick / Custom" menu. Picking Quick
#      surfaces the preset menu (with a "Custom" escape hatch); picking
#      Custom anywhere falls through to the full interactive wizard.
#
# Both new paths converge on the existing CONFIG_FILE block by composing
# a temporary file on the fly. Validation logic stays single-sourced.
build_config_from_preset() {
    local preset_name="$1"
    local preset_file="${TEMPLATES_DIR}/${preset_name}.env"

    if [[ ! -f "$preset_file" ]]; then
        warn "preset not found: ${preset_name}"
        list_presets >&2
        die "pick one of the presets above (or omit PRESET= to use the full wizard)"
    fi

    # PROJECT_NAME: honour env-var (CLI / .env) when present, else prompt.
    if [[ -z "${PROJECT_NAME:-}" ]]; then
        local default_name
        default_name="$(basename "$REPO_ROOT" | tr -cd '[:alnum:]-_' | tr '[:upper:]' '[:lower:]')"
        [[ -z "$default_name" || "$default_name" == "magento-docker-bootstrap" ]] && default_name="myproject"
        while true; do
            PROJECT_NAME=$(ask "Project name (used for network, volumes, container prefix)" "$default_name")
            if [[ "$PROJECT_NAME" =~ ^[a-z][a-z0-9_-]{1,30}$ ]]; then break; fi
            warn "lowercase letters, digits, '-' or '_' only; must start with a letter (max 31 chars)"
        done
    fi

    # SITE_HOST: env-var wins; otherwise derive from project name.
    SITE_HOST="${SITE_HOST:-${PROJECT_NAME}.local}"

    # USE_NODE: env-var wins; otherwise prompt. Presets deliberately omit
    # USE_NODE so the wizard can ask it (most users don't need Node).
    if [[ -z "${USE_NODE:-}" ]]; then
        USE_NODE=$(ask_yn "Add Node.js container (frontend tooling, Vite HMR)?" "n")
    fi

    # Compose a synthetic CONFIG_FILE so the existing non-interactive
    # validation path runs unchanged. The temp file gets removed on EXIT
    # even if validation later die()s.
    local tmpfile
    tmpfile="$(mktemp -t magento-preset-XXXXXX.env)"
    {
        cat "$preset_file"
        printf 'PROJECT_NAME=%s\n' "$PROJECT_NAME"
        printf 'SITE_HOST=%s\n'    "$SITE_HOST"
        printf 'USE_NODE=%s\n'     "$USE_NODE"
    } > "$tmpfile"
    trap 'rm -f "'"$tmpfile"'"' EXIT

    CONFIG_FILE="$tmpfile"
    _CONFIG_FROM_PRESET="$preset_name"
}

# Path 1: PRESET= env var → straight into the preset path.
if [[ -n "${PRESET:-}" && -z "${CONFIG_FILE:-}" ]]; then
    build_config_from_preset "$PRESET"
# Path 2: no flags + TTY → Quick / Custom dispatcher.
elif [[ -z "${CONFIG_FILE:-}" && -t 0 ]]; then
    INITIAL_CHOICE=$(choose "How do you want to set this up?" \
        "Quick    — pick a curated stack preset    (2 quick questions)" \
        "Custom   — full wizard, every option      (8 questions)")
    if [[ "$INITIAL_CHOICE" == Quick* ]]; then
        _preset_names=(); _preset_labels=()
        if compgen -G "${TEMPLATES_DIR}/*.env" > /dev/null; then
            for f in "${TEMPLATES_DIR}"/*.env; do
                _n="$(basename "$f" .env)"
                _d="$(grep -m1 '^# Description:' "$f" | sed 's/^# Description: *//')"
                _preset_names+=("$_n")
                _preset_labels+=("$(printf '%-20s %s' "$_n" "$_d")")
            done
        fi
        if [[ ${#_preset_names[@]} -eq 0 ]]; then
            warn "no presets found in ${TEMPLATES_DIR} — falling back to the custom wizard"
        else
            # Escape hatch: pick Custom from inside the preset menu and
            # we fall through to the existing interactive flow.
            _preset_labels+=("$(printf '%-20s %s' 'Custom' '— none of the above, go to full wizard')")
            echo
            PRESET_CHOICE=$(choose "Pick a preset:" "${_preset_labels[@]}")
            if [[ "$PRESET_CHOICE" != Custom* ]]; then
                # The label is `<name>  …` padded to 20 chars; first whitespace-
                # separated token is the preset name.
                _picked="${PRESET_CHOICE%% *}"
                build_config_from_preset "$_picked"
            fi
        fi
    fi
fi

# =====================================================================
# Non-interactive mode (CI / scripted setups)
# =====================================================================
# If CONFIG_FILE is set, read all answers from that file instead of
# prompting. The file is a shell-sourceable subset of .env with these
# required keys: PROJECT_NAME, SITE_HOST, FLAVOUR, MAGENTO_VERSION,
# PHP_VERSION, DB_ENGINE, DB_VERSION, USE_VARNISH, USE_NODE.
#
# Usage: CONFIG_FILE=path/to/answers.env make configure
# Or:    make configure FILE=path/to/answers.env
# (the Makefile target translates FILE into CONFIG_FILE)
#
# The preset dispatcher above can also set CONFIG_FILE to a temporary
# composed file — same validation, different origin.
# ---------------------------------------------------------------------
if [[ -n "${CONFIG_FILE:-}" ]]; then
    [[ -f "$CONFIG_FILE" ]] || die "CONFIG_FILE not found: $CONFIG_FILE"
    if [[ -n "${_CONFIG_FROM_PRESET:-}" ]]; then
        say "Using preset ${C_GREEN}${_CONFIG_FROM_PRESET}${C_RESET}"
    else
        say "Non-interactive mode → reading answers from ${C_GREEN}${CONFIG_FILE}${C_RESET}"
    fi

    # shellcheck disable=SC1090
    set -a; . "$CONFIG_FILE"; set +a

    # Validate required keys
    for required in PROJECT_NAME SITE_HOST FLAVOUR MAGENTO_VERSION \
                    PHP_VERSION DB_ENGINE DB_VERSION \
                    OPENSEARCH_VERSION USE_VARNISH USE_NODE; do
        if [[ -z "${!required:-}" ]]; then
            die "$CONFIG_FILE missing required key: $required"
        fi
    done

    # Validate PROJECT_NAME format
    [[ "$PROJECT_NAME" =~ ^[a-z][a-z0-9_-]{1,30}$ ]] \
        || die "PROJECT_NAME must match ^[a-z][a-z0-9_-]{1,30}$ (got: $PROJECT_NAME)"

    # Resolve flavour key + version map
    case "$FLAVOUR" in
        magento|"Magento Open Source"|"Magento 2"*)
            FLAVOUR_KEY="magento"; FLAVOUR="Magento 2 (Open Source / Adobe Commerce)"
            declare -n VER_MAP=MAGENTO_VERSIONS ;;
        mageos|MageOS)
            FLAVOUR_KEY="mageos"; FLAVOUR="MageOS"
            declare -n VER_MAP=MAGEOS_VERSIONS ;;
        *) die "FLAVOUR must be 'magento' or 'mageos' (got: $FLAVOUR)" ;;
    esac

    # Validate MAGENTO_VERSION exists in the chosen map
    [[ -n "${VER_MAP[$MAGENTO_VERSION]:-}" ]] \
        || die "$FLAVOUR has no version $MAGENTO_VERSION in the compatibility matrix"

    declare -A SPEC
    parse_kv "${VER_MAP[$MAGENTO_VERSION]}" SPEC

    # Validate PHP_VERSION is allowed for this Magento release
    read -ra PHP_OPTS <<< "${SPEC[php]}"
    php_ok=0
    for v in "${PHP_OPTS[@]}"; do [[ "$v" == "$PHP_VERSION" ]] && php_ok=1; done
    [[ $php_ok -eq 1 ]] || die "PHP $PHP_VERSION is not compatible with $FLAVOUR $MAGENTO_VERSION (allowed: ${PHP_OPTS[*]})"

    # Validate DB engine + version
    case "$DB_ENGINE" in
        mariadb|mysql) ;;
        *) die "DB_ENGINE must be 'mariadb' or 'mysql' (got: $DB_ENGINE)" ;;
    esac
    # MySQL was dropped from 2.4.6 / 2.4.7 after MySQL 8.0 EOS (Apr 2026).
    # Reject configs that pin DB_ENGINE=mysql for a release with no mysql=
    # entry in the SPEC.
    if [[ "$DB_ENGINE" == "mysql" && -z "${SPEC[mysql]:-}" ]]; then
        die "MySQL is not certified on $FLAVOUR $MAGENTO_VERSION (set DB_ENGINE=mariadb)"
    fi
    read -ra DB_OPTS <<< "${SPEC[$DB_ENGINE]}"
    db_ok=0
    for v in "${DB_OPTS[@]}"; do [[ "$v" == "$DB_VERSION" ]] && db_ok=1; done
    [[ $db_ok -eq 1 ]] || die "$DB_ENGINE $DB_VERSION is not compatible with $FLAVOUR $MAGENTO_VERSION (allowed: ${DB_OPTS[*]})"

    # Validate OpenSearch version
    read -ra OS_OPTS <<< "${SPEC[opensearch]}"
    os_ok=0
    for v in "${OS_OPTS[@]}"; do [[ "$v" == "$OPENSEARCH_VERSION" ]] && os_ok=1; done
    [[ $os_ok -eq 1 ]] || die "OpenSearch $OPENSEARCH_VERSION is not compatible with $FLAVOUR $MAGENTO_VERSION (allowed: ${OS_OPTS[*]})"

    # Validate CACHE_ENGINE (optional - defaults to valkey when available,
    # otherwise redis). Reject mismatches against the SPEC: e.g. setting
    # CACHE_ENGINE=redis on 2.4.9 (where Adobe certifies only Valkey) is
    # the kind of drift we want to catch in fixtures.
    if [[ -z "${CACHE_ENGINE:-}" ]]; then
        if [[ -n "${SPEC[valkey]:-}" ]]; then CACHE_ENGINE="valkey"; else CACHE_ENGINE="redis"; fi
    fi
    case "$CACHE_ENGINE" in
        redis)
            [[ -n "${SPEC[redis]:-}" ]] \
                || die "CACHE_ENGINE=redis is not certified on $FLAVOUR $MAGENTO_VERSION (Adobe dropped Redis - use CACHE_ENGINE=valkey)" ;;
        valkey)
            [[ -n "${SPEC[valkey]:-}" ]] \
                || die "CACHE_ENGINE=valkey is not available on $FLAVOUR $MAGENTO_VERSION (use CACHE_ENGINE=redis)" ;;
        *)
            die "CACHE_ENGINE must be 'redis' or 'valkey' (got: $CACHE_ENGINE)" ;;
    esac

    # Normalise yes/no values
    case "$USE_VARNISH" in y|yes|Y|YES|true|1)  USE_VARNISH=yes ;; *) USE_VARNISH=no ;; esac
    case "$USE_NODE"    in y|yes|Y|YES|true|1)  USE_NODE=yes    ;; *) USE_NODE=no    ;; esac

    # Derived values that the interactive flow computes
    SITE_NAME="$(echo "${PROJECT_NAME:0:1}" | tr '[:lower:]' '[:upper:]')${PROJECT_NAME:1}"

    ok "validated config: ${FLAVOUR} ${MAGENTO_VERSION} / PHP ${PHP_VERSION} / ${DB_ENGINE}:${DB_VERSION} / OpenSearch ${OPENSEARCH_VERSION} / cache ${CACHE_ENGINE}"

    # Skip ahead to the .env writing step
    SKIP_INTERVIEW=1
fi

if [[ "${SKIP_INTERVIEW:-0}" -ne 1 ]]; then

# =====================================================================
# Q1: project name
# =====================================================================
DEFAULT_NAME="$(basename "$REPO_ROOT" | tr -cd '[:alnum:]-_' | tr '[:upper:]' '[:lower:]')"
[[ -z "$DEFAULT_NAME" || "$DEFAULT_NAME" == "magento-docker-bootstrap" ]] && DEFAULT_NAME="myproject"

while true; do
    PROJECT_NAME=$(ask "Project name (used for network, volumes, container prefix)" "$DEFAULT_NAME")
    if [[ "$PROJECT_NAME" =~ ^[a-z][a-z0-9_-]{1,30}$ ]]; then break; fi
    warn "lowercase letters, digits, '-' or '_' only; must start with a letter (max 31 chars)"
done

# =====================================================================
# Q2: local domain
# =====================================================================
SITE_HOST=$(ask "Local domain" "${PROJECT_NAME}.local")
SITE_NAME="$(echo "${PROJECT_NAME:0:1}" | tr '[:lower:]' '[:upper:]')${PROJECT_NAME:1}"

# =====================================================================
# Q3: Magento flavour + version
# =====================================================================
echo
FLAVOUR=$(choose "Which platform do you want?" "Magento 2 (Open Source / Adobe Commerce)" "MageOS")
case "$FLAVOUR" in
    "Magento 2"*)         declare -n VER_MAP=MAGENTO_VERSIONS; FLAVOUR_KEY="magento" ;;
    "MageOS")             declare -n VER_MAP=MAGEOS_VERSIONS;  FLAVOUR_KEY="mageos"  ;;
esac

# sort versions descending so the newest is on top
mapfile -t VERSION_LIST < <(printf '%s\n' "${!VER_MAP[@]}" | sort -rV)
echo
MAGENTO_VERSION=$(choose "Which ${FLAVOUR} version?" "${VERSION_LIST[@]}")

declare -A SPEC
parse_kv "${VER_MAP[$MAGENTO_VERSION]}" SPEC

# =====================================================================
# Q4: PHP version
# =====================================================================
read -ra PHP_OPTS <<< "${SPEC[php]}"
PHP_RECOMMENDED="${SPEC[recommended]}"
echo
say "PHP versions compatible with ${FLAVOUR} ${MAGENTO_VERSION}: ${PHP_OPTS[*]}  (recommended: ${PHP_RECOMMENDED})"
PHP_VERSION=$(choose "Pick a PHP version" "${PHP_OPTS[@]}")

# =====================================================================
# Q5: database engine + version
# =====================================================================
# Skip the engine question on releases where Adobe / MageOS dropped MySQL
# certification (currently 2.4.6 and 2.4.7 on-prem after the MySQL 8.0
# EOS on 30 Apr 2026). When `mysql=` is missing from the spec, auto-pick
# MariaDB; the user can still override DB_VERSION below.
echo
if [[ -n "${SPEC[mysql]:-}" ]]; then
    DB_ENGINE=$(choose "Database engine" "mariadb" "mysql")
else
    DB_ENGINE="mariadb"
    say "MySQL is not certified on ${FLAVOUR} ${MAGENTO_VERSION} (Adobe dropped support after MySQL 8.0 EOS, Apr 2026). Auto-selecting MariaDB."
fi
read -ra DB_OPTS <<< "${SPEC[$DB_ENGINE]}"
echo
DB_VERSION=$(choose "Pick a ${DB_ENGINE} version" "${DB_OPTS[@]}")

# =====================================================================
# Q5.5: cache backend (Redis or Valkey)
# =====================================================================
# Adobe has been replacing Redis with Valkey across the 2.4.x line since
# 2.4.6-p11 (Redis 7.2 EOS + Redis license change). On 2.4.9 Adobe drops
# Redis entirely from the certified matrix (only `valkey=` in the SPEC).
# Three cases:
#   1. SPEC has both redis= and valkey= -> ask, default valkey.
#   2. SPEC has only valkey= -> auto-pick valkey, no question.
#   3. SPEC has only redis=  -> auto-pick redis, no question.
echo
if [[ -n "${SPEC[redis]:-}" && -n "${SPEC[valkey]:-}" ]]; then
    CACHE_CHOICE=$(choose "Cache backend (Valkey is Adobe's current default; Redis kept for legacy patches)" \
        "valkey   (recommended - Valkey ${SPEC[valkey_recommended]})" \
        "redis    (legacy - Redis ${SPEC[redis]})")
    case "$CACHE_CHOICE" in
        valkey*) CACHE_ENGINE="valkey" ;;
        redis*)  CACHE_ENGINE="redis"  ;;
    esac
elif [[ -n "${SPEC[valkey]:-}" ]]; then
    CACHE_ENGINE="valkey"
    say "Cache backend: ${C_GREEN}valkey ${SPEC[valkey_recommended]}${C_RESET} (Adobe does not certify Redis on ${FLAVOUR} ${MAGENTO_VERSION})."
else
    CACHE_ENGINE="redis"
    say "Cache backend: ${C_GREEN}redis ${SPEC[redis]}${C_RESET}."
fi

# =====================================================================
# Q6: OpenSearch version
# =====================================================================
read -ra OS_OPTS <<< "${SPEC[opensearch]}"
OS_RECOMMENDED="${SPEC[opensearch_recommended]}"
echo
say "OpenSearch versions compatible with ${FLAVOUR} ${MAGENTO_VERSION}: ${OS_OPTS[*]}  (recommended: ${OS_RECOMMENDED})"
# MageOS-specific hint: the official matrix marks OpenSearch 3 as the
# preferred engine for new installations (2.2.x onwards). If we offer any
# 3.x tag for this MageOS release, surface the "fresh-install" advice so
# the user can make an informed choice.
if [[ "$FLAVOUR_KEY" == "mageos" ]] && [[ " ${OS_OPTS[*]} " == *" 3."* ]]; then
    say "MageOS recommends OpenSearch 3 for new installations (https://mage-os.org/get-started/system-requirements/)."
fi
OPENSEARCH_VERSION=$(choose "Pick an OpenSearch version" "${OS_OPTS[@]}")

# =====================================================================
# Q7: Varnish?
# =====================================================================
echo
USE_VARNISH=$(ask_yn "Enable Varnish full-page cache?" "n")

# =====================================================================
# Q8: Node.js?
# =====================================================================
echo
USE_NODE=$(ask_yn "Add Node.js container (frontend tooling, Vite HMR)?" "n")

fi  # end SKIP_INTERVIEW guard — both branches converge here

# ---------------------------------------------------------------------
# Auto-select Redis / Valkey / Varnish image versions from the per-release
# spec. These are not interactive choices: Adobe / MageOS publish exact
# compat tables, and picking a mismatched cache or Varnish is the kind of
# subtle breakage we want to make impossible. Honour any explicit override
# coming from CONFIG_FILE (so a CI fixture can pin a specific tag) but
# otherwise fall back to the matrix-recommended version for the chosen
# release. REDIS_VERSION and VALKEY_VERSION are both written to .env even
# when only one is active - lets users flip CACHE_ENGINE without re-running
# the wizard.
# ---------------------------------------------------------------------
REDIS_VERSION="${REDIS_VERSION:-${SPEC[redis]:-}}"
VALKEY_VERSION="${VALKEY_VERSION:-${SPEC[valkey_recommended]:-${SPEC[valkey]:-}}}"
VARNISH_VERSION="${VARNISH_VERSION:-${SPEC[varnish]}}"

# Composer image tag for the php-fpm build, from the same per-release spec
# (an explicit COMPOSER_VERSION wins, e.g. to pin the 2.2 LTS line).
COMPOSER_VERSION="${COMPOSER_VERSION:-${SPEC[composer]:-2}}"

# php-fpm image source: "yes" starts from the published base image and
# only builds the host-specific layer, "no" builds everything locally.
# render-compose.sh decides the actual base (a pinned Composer or n98
# version always means a local build).
case "${PREBUILT_IMAGES:-no}" in y|yes|Y|YES|true|1) PREBUILT_IMAGES=yes ;; *) PREBUILT_IMAGES=no ;; esac
if [[ "$PREBUILT_IMAGES" == "yes" ]]; then
    PHP_IMAGE_SUMMARY="prebuilt base + local user layer"
else
    PHP_IMAGE_SUMMARY="built locally"
fi

# Optional RabbitMQ service for Magento's message queues. Not a wizard
# question: set USE_RABBITMQ=yes on the command line, in the answers file
# or in .env. Adobe lists RabbitMQ 4.3 for the current patch of every
# supported line (2.4.6-p15, 2.4.7-p10, 2.4.8-p5, 2.4.9; system
# requirements page of 13 Oct 2026).
case "${USE_RABBITMQ:-no}" in y|yes|Y|YES|true|1) USE_RABBITMQ=yes ;; *) USE_RABBITMQ=no ;; esac
RABBITMQ_VERSION="${RABBITMQ_VERSION:-4.3}"

# Host ports. With a native Docker engine on Linux the host reaches every
# container on its own IP (10.10.X.N), so nothing has to be published:
# several projects run side by side and no service listens on the LAN.
# Docker Desktop, WSL and rootless Docker cannot route to container IPs;
# the docker0 bridge on the host is the sign of a native engine. Those, and
# macOS / Windows, keep publishing on localhost. An explicit PUBLISH_PORTS
# (command line, answers file, existing .env) wins on Linux.
# "proxy" is never the default and works on every OS: one router container
# takes ports 80 and 443 for all projects (dockerimages/bin/router.sh).
default_publish_ports() {
    if [[ "$HOST_OS" == "linux" && -d /sys/class/net/docker0 ]] \
            && ! grep -qi microsoft /proc/version 2>/dev/null; then
        echo "no"
    else
        echo "yes"
    fi
}
case "${PUBLISH_PORTS:-}" in
    n|no|N|NO|false|0)  PUBLISH_PORTS=no ;;
    y|yes|Y|YES|true|1) PUBLISH_PORTS=yes ;;
    proxy|PROXY)        PUBLISH_PORTS=proxy ;;
    *)                  PUBLISH_PORTS="$(default_publish_ports)" ;;
esac
if [[ "$HOST_OS" != "linux" && "$PUBLISH_PORTS" == "no" ]]; then PUBLISH_PORTS=yes; fi
# In proxy mode the subnet number also sets the project's host ports
# (20000 + number * 10 + n), so it has to be unique on this machine. On
# Linux the free-subnet search has seen to that. Elsewhere no subnet is
# assigned and every project gets the same placeholder: take the first
# number that no other project's web container carries as its port base.
pick_port_base() {
    local taken="" third
    if command -v docker >/dev/null 2>&1; then
        taken="$(docker ps -a --filter label=bootstrap.port-base \
            --format '{{.Label "com.docker.compose.project"}} {{.Label "bootstrap.port-base"}}' 2>/dev/null \
            | awk -v own="$PROJECT_NAME" '$1 != own { print $2 }' | tr '\n' ' ' || true)"
    fi
    for third in "${SUBNET_CANDIDATES[@]}"; do
        if [[ " $taken " != *" $third "* ]]; then echo "$third"; return; fi
    done
    echo "5"
}
if [[ "$PUBLISH_PORTS" == "proxy" && "$HOST_OS" != "linux" ]]; then
    SUBNET_BASE="$(pick_port_base)"
fi
if [[ "$PUBLISH_PORTS" == "no" ]]; then
    PORTS_SUMMARY="not published: services answer on 10.10.${SUBNET_BASE}.N (PUBLISH_PORTS=yes for localhost)"
elif [[ "$PUBLISH_PORTS" == "proxy" ]]; then
    PORTS_SUMMARY="proxy: the shared router takes 80 and 443, the other services answer on localhost:$(( 20000 + SUBNET_BASE * 10 )) and up"
else
    PORTS_SUMMARY="published on localhost"
fi

# Pick the cache summary line based on the engine actually selected, so the
# user sees the exact image tag the renderer will use.
if [[ "$CACHE_ENGINE" == "valkey" ]]; then
    CACHE_SUMMARY="valkey/valkey:${VALKEY_VERSION}-alpine"
else
    CACHE_SUMMARY="redis:${REDIS_VERSION}-alpine"
fi

# =====================================================================
# Summary + confirm
# =====================================================================
cat <<EOF

${C_BOLD}─── Summary ──────────────────────────────────────────${C_RESET}
  Project name      : ${C_GREEN}${PROJECT_NAME}${C_RESET}
  Local domain      : ${C_GREEN}${SITE_HOST}${EXTRA_DOMAINS:+  (and EXTRA_DOMAINS: ${EXTRA_DOMAINS})}${C_RESET}
  Platform          : ${C_GREEN}${FLAVOUR} ${MAGENTO_VERSION}${C_RESET}
  PHP               : ${C_GREEN}${PHP_VERSION}${C_RESET}
  php-fpm image     : ${C_GREEN}${PHP_IMAGE_SUMMARY} (composer:${COMPOSER_VERSION})${C_RESET}
  Database          : ${C_GREEN}${DB_ENGINE}:${DB_VERSION}${C_RESET}
  OpenSearch        : ${C_GREEN}opensearchproject/opensearch:${OPENSEARCH_VERSION}${C_RESET}
  Cache (${CACHE_ENGINE})    : ${C_GREEN}${CACHE_SUMMARY}${C_RESET}
  Varnish           : ${C_GREEN}${USE_VARNISH}$([[ "$USE_VARNISH" == "yes" ]] && echo " (varnish:${VARNISH_VERSION})")${C_RESET}
  Node.js           : ${C_GREEN}${USE_NODE}${C_RESET}
  RabbitMQ          : ${C_GREEN}${USE_RABBITMQ}$([[ "$USE_RABBITMQ" == "yes" ]] && echo " (rabbitmq:${RABBITMQ_VERSION})")${C_RESET}
  Host ports        : ${C_GREEN}${PORTS_SUMMARY}${C_RESET}
  Static IPs        : ${C_GREEN}$([[ "$HOST_OS" == "linux" ]] && echo "yes (10.10.${SUBNET_BASE}.0/24)" || echo no)${C_RESET}
  Container user    : ${C_GREEN}www-data as ${HOST_UID}:${HOST_GID} (your host ids)${C_RESET}
${C_BOLD}──────────────────────────────────────────────────────${C_RESET}

EOF

if [[ "${SKIP_INTERVIEW:-0}" -eq 1 ]]; then
    say "non-interactive mode → skipping confirmation"
else
    CONFIRM=$(ask_yn "Generate configuration with these values?" "y")
    [[ "$CONFIRM" != "yes" ]] && die "aborted by user"
fi

# =====================================================================
# Write .env
# =====================================================================
cat > "$ENV_FILE" <<EOF
# Generated by ${0##*/} on $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# Edit values then re-run \`make rebuild\` to regenerate compose.yaml.
COMPOSE_PROJECT_NAME=${PROJECT_NAME}
PROJECT_NAME=${PROJECT_NAME}
SITE_HOST=${SITE_HOST}
SITE_NAME=${SITE_NAME}

# More domains for the same store (multi-store, multi-website). Comma
# separated, each one as domain[:code[:store|website]]:
#   EXTRA_DOMAINS=de.shop.local:german,fr.shop.local:fr_site:website
# nginx serves them and tells Magento which store view or website each one
# opens; the certificate, php-fpm, \`make sethostip\` and \`make doctor\`
# follow. After a change: \`make rebuild-config && make up\`, then
# \`make sethostip\`. The base URLs in Magento are yours to set.
EXTRA_DOMAINS=${EXTRA_DOMAINS:-}

FLAVOUR=${FLAVOUR_KEY}
MAGENTO_VERSION=${MAGENTO_VERSION}

PHP_VERSION=${PHP_VERSION}
DB_ENGINE=${DB_ENGINE}
DB_VERSION=${DB_VERSION}
OPENSEARCH_VERSION=${OPENSEARCH_VERSION}

# Cache backend - "valkey" (Adobe default since 2.4.6-p11) or "redis".
# render-compose.sh switches the cache service image based on this value.
# The service NAME stays "redis" in compose so phpredis hostnames in
# app/etc/env.php keep working unchanged.
CACHE_ENGINE=${CACHE_ENGINE}

# Cache + Varnish image tags - auto-selected from the per-release compat
# matrix in init.sh. Override only if you know your codebase needs a
# different version than Adobe / MageOS officially certify. REDIS_VERSION
# and VALKEY_VERSION are both written so you can flip CACHE_ENGINE without
# re-running the wizard. Lines with no value are intentional - they mean
# Adobe does not certify that engine for this Magento release.
REDIS_VERSION=${REDIS_VERSION}
VALKEY_VERSION=${VALKEY_VERSION}
VARNISH_VERSION=${VARNISH_VERSION}

# n98-magerun2 release baked into the php-fpm image. "auto" picks the latest
# phar, except on PHP 8.1 where it pins 9.5.1 (n98 10.x requires PHP 8.2+).
# Set an explicit version (e.g. 9.5.1) to pin, then rebuild php-fpm.
N98_VERSION=${N98_VERSION:-auto}

# Composer image tag baked into the php-fpm image (composer:TAG). "2"
# tracks the latest 2.x release, so every rebuild picks up Composer
# security fixes. Pin it (2.2 for the LTS line, or an exact 2.11.4) only
# when a project needs it, then rebuild php-fpm.
COMPOSER_VERSION=${COMPOSER_VERSION}

# php-fpm image source. "no" builds the whole image on this machine (a few
# minutes). "yes" starts from the published base image (PHP, extensions,
# Composer, n98) and builds only the host-specific layer, which takes
# seconds. A pinned COMPOSER_VERSION or N98_VERSION always builds locally.
# PREBUILT_PHP_IMAGE overrides the repository the base image comes from
# (tag = PHP_VERSION); empty means the bootstrap's own published image.
PREBUILT_IMAGES=${PREBUILT_IMAGES}
PREBUILT_PHP_IMAGE=${PREBUILT_PHP_IMAGE:-}

USE_VARNISH=${USE_VARNISH}
USE_NODE=${USE_NODE}

# Optional RabbitMQ service for Magento's message queues (yes / no). On an
# installed project also run the setup:config:set --amqp-* command from the
# README; \`make install\` does it by itself.
USE_RABBITMQ=${USE_RABBITMQ}
RABBITMQ_VERSION=${RABBITMQ_VERSION}

HOST_OS=${HOST_OS}

# Publish service ports on the host (localhost:8080, :8025, :3300, ...).
# "no" (Linux only) publishes none: every service answers on its container
# IP, so several projects run side by side and nothing listens on the LAN.
# "proxy" (every OS, experimental) runs several projects at once where
# container IPs cannot be reached (macOS, Windows, WSL): one small router
# container takes ports 80 and 443 for all of them and finds each project
# by its domain; the other services answer on
# localhost:<20000 + DOCKER_SUBNET_BASE * 10 + n>.
# \`make up\` prints the addresses. Change, then \`make rebuild-config && make up\`.
PUBLISH_PORTS=${PUBLISH_PORTS}

# Xdebug in php-fpm: on | off. Off by default, because a loaded Xdebug
# slows every request down even when nobody debugs. Switch with
# \`make xdebug-on\` / \`make xdebug-off\` (they edit this key).
XDEBUG=${XDEBUG:-off}

# Host user identity captured at configure time. www-data (php-fpm), nginx
# (web) and node (nodejs) are remapped to these ids when the images build,
# so httpdocs/ has the same owner inside and outside the containers. To
# change: edit, then \`make rebuild-config\` and \`docker compose build\`.
HOST_UID=${HOST_UID}
HOST_GID=${HOST_GID}

# Third octet of the /24 subnet (Linux only — macOS uses service-name DNS).
# Container IPs are derived: db=.2 redis=.3 web=.4 php-fpm=.5 opensearch=.6
# nodejs=.7 mailpit=.8 phpmyadmin=.9 varnish=.10 rabbitmq=.11
# Edit and run \`make rebuild-config\` if you hit a subnet conflict.
# With PUBLISH_PORTS=proxy the number also sets the host ports of this
# project (20000 + number * 10 + n), so each project needs its own.
DOCKER_SUBNET_BASE=${SUBNET_BASE}

# DB credentials (used by both Compose env vars and \`make install\`)
MYSQL_ROOT_PASSWORD=root
MYSQL_DATABASE=magento
MYSQL_USER=magento
MYSQL_PASSWORD=magento

# Magento admin defaults — change for shared environments
ADMIN_USER=admin
ADMIN_PASSWORD=admin123
ADMIN_EMAIL=admin@${SITE_HOST}
ADMIN_FIRSTNAME=Admin
ADMIN_LASTNAME=User
EOF
ok "wrote ${ENV_FILE}"

# =====================================================================
# Render compose.yaml from template
# =====================================================================
"${REPO_ROOT}/dockerimages/bin/render-compose.sh"
ok "wrote ${COMPOSE_FILE}"

# =====================================================================
# Hint /etc/hosts entry
# =====================================================================
cat <<EOF

${C_BOLD}─── Next steps ───────────────────────────────────────${C_RESET}

  1. Build & start containers:

       ${C_GREEN}make up${C_RESET} or ${C_GREEN}make init${C_RESET}

  2. Add the domain to your hosts file (admin / sudo required):

       ${C_GREEN}make sethostip${C_RESET}

  3. Place your Magento codebase in ${C_GREEN}./httpdocs${C_RESET}
     (or run \`make install\` for a fresh setup, or \`make import-db\`
     to import an existing dump from ./db_dumps/).

  4. Open: ${C_GREEN}https://${SITE_HOST}${C_RESET}

${C_BOLD}──────────────────────────────────────────────────────${C_RESET}

${C_DIM}magento-docker-bootstrap by Sergiu Ro. · ropot.dev${C_RESET}

EOF
