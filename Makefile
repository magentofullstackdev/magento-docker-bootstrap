# =====================================================================
# Magento / MageOS Docker Bootstrap — Makefile
#
# Run `make help` for a list of targets.
# =====================================================================

SHELL          := /usr/bin/env bash
.SHELLFLAGS    := -eu -o pipefail -c
.DEFAULT_GOAL  := help

# Use docker compose (v2) where available, fall back to docker-compose.
DC := $(shell command -v docker >/dev/null && docker compose version >/dev/null 2>&1 && echo "docker compose" || echo "docker-compose")

# Pull project name + site host from .env if present.
ifneq (,$(wildcard ./.env))
    include .env
    export
endif

# `make configure` starts a new configuration, so the keys the configurator
# derives from the compatibility matrix must not be inherited from the .env
# included above: a Valkey 8.1 / Varnish 7.7 left by a MageOS setup would
# otherwise stick to a Magento 2.4.9 one. Only values that come from the
# file are dropped; one given on the command line still wins
# (make configure PRESET=... VARNISH_VERSION=7.7).
CONFIGURE_FRESH_KEYS := REDIS_VERSION VALKEY_VERSION VARNISH_VERSION COMPOSER_VERSION
CONFIGURE_ENV := env $(foreach k,$(CONFIGURE_FRESH_KEYS),$(if $(filter file,$(origin $(k))),-u $(k)))

PROJECT       ?= $(COMPOSE_PROJECT_NAME)
SITE_HOST     ?= magento.local
# Every domain the store answers on: SITE_HOST, then the domain part of each
# EXTRA_DOMAINS entry (domain[:code[:store|website]], comma separated).
comma         := ,
EXTRA_ENTRIES := $(subst $(comma), ,$(EXTRA_DOMAINS))
ALL_HOSTS     := $(SITE_HOST) $(foreach entry,$(EXTRA_ENTRIES),$(firstword $(subst :, ,$(entry))))
PHP_EXEC      := $(DC) exec -u www-data php-fpm
PHP_EXEC_ROOT := $(DC) exec php-fpm

# Block until every service with a healthcheck (db, cache, OpenSearch,
# php-fpm, mail) reports healthy, so the next command can use the stack
# straight away. Compose v2 only; docker-compose v1 has no --wait.
ifeq ($(DC),docker compose)
    WAIT := --wait --wait-timeout 300
endif
WAIT_HINT := (echo "✗ a service did not become healthy in time - check 'make ps' and 'make logs'" >&2; exit 1)

# $(call cli,VAR): the value of VAR when it was given on the command line,
# empty otherwise. For short, generic names (NAME, VERSION, ...) that a
# shell may well export for its own purposes.
cli = $(if $(filter command line,$(origin $(1))),$($(1)))

# Database snapshots (dockerimages/bin/snapshot.sh). SNAPSHOT=no, on the
# command line or in .env, turns the automatic ones off.
SNAPSHOT_SH := DC="$(DC)" SNAPSHOT="$(SNAPSHOT)" bash dockerimages/bin/snapshot.sh

# What `make create-project` installs: by default the release picked in
# `make configure`. REPO= / PACKAGE= / VERSION= replace one part each.
ifeq ($(FLAVOUR),mageos)
    CP_REPO    := https://repo.mage-os.org/
    CP_PACKAGE := mage-os/project-community-edition
    CP_VERSION := $(MAGENTO_VERSION)
else
    CP_REPO    := https://repo.magento.com/
    CP_PACKAGE := magento/project-community-edition
    # MAGENTO_VERSION is a release line (2.4.8): the constraint resolves to
    # its newest patch (2.4.8-p5), the one the compatibility matrix follows.
    CP_VERSION := $(MAGENTO_VERSION).*
endif

# Where the helper services answer. With PUBLISH_PORTS=no (Linux) nothing
# is published on the host and each service is reached on its container IP.
# With PUBLISH_PORTS=proxy each project has host ports of its own, counted
# from 20000 + DOCKER_SUBNET_BASE * 10 (render-compose.sh assigns them).
ifeq ($(PUBLISH_PORTS)-$(HOST_OS),no-linux)
    IP_BASE      := 10.10.$(DOCKER_SUBNET_BASE)
    URL_PMA      := http://$(IP_BASE).9
    URL_MAIL     := http://$(IP_BASE).8:8025
    URL_VARNISH  := http://$(IP_BASE).10
    URL_RABBITMQ := http://$(IP_BASE).11:15672
    DB_ADDRESS   := $(IP_BASE).2:3306
else ifeq ($(PUBLISH_PORTS),proxy)
    PORT_PREFIX  := $(shell echo $$(( 2000 + $(or $(DOCKER_SUBNET_BASE),5) )))
    URL_PMA      := http://localhost:$(PORT_PREFIX)1
    URL_MAIL     := http://localhost:$(PORT_PREFIX)2
    URL_VARNISH  := http://localhost:$(PORT_PREFIX)4
    URL_RABBITMQ := http://localhost:$(PORT_PREFIX)5
    URL_NODE     := http://localhost:$(PORT_PREFIX)7
    DB_ADDRESS   := localhost:$(PORT_PREFIX)0
else
    URL_PMA      := http://localhost:8080
    URL_MAIL     := http://localhost:8025
    URL_VARNISH  := http://localhost:8081
    URL_RABBITMQ := http://localhost:15672
    DB_ADDRESS   := localhost:3300
endif

# Pretty banner shown after `up` / `start` / `init` / `rebuild`.
define BANNER
@echo ""
@echo "===================== OK ====================="
@echo ""
@echo "      Accedi:"
@echo ""
@echo "      Web server:   https://$(SITE_HOST)/"
@for entry in $(EXTRA_ENTRIES); do \
    IFS=: read -r domain code kind <<< "$$entry"; \
    if [[ "$$kind" == website ]]; then kind="website"; else kind="store view"; fi; \
    echo "                    https://$$domain/$${code:+  ($$kind $$code)}"; \
done
@echo "      PHPMyAdmin:   $(URL_PMA)"
@echo "      Local emails: $(URL_MAIL)"
@echo "      Database:     $(DB_ADDRESS)"
@if [ "$(USE_VARNISH)" = "yes" ]; then echo "      Varnish:      $(URL_VARNISH)"; fi
@if [ "$(USE_RABBITMQ)" = "yes" ]; then echo "      RabbitMQ:     $(URL_RABBITMQ)  (magento / magento)"; fi
@if [ -n "$(URL_NODE)" ] && [ "$(USE_NODE)" = "yes" ]; then echo "      Node / Vite:  $(URL_NODE)"; fi
@echo "      Xdebug:       $(if $(filter on yes true 1,$(XDEBUG)),on  (make xdebug-off),off  (make xdebug-on))"
@echo ""
@echo "===================== OK ====================="
@echo ""
endef

# ---------------------------------------------------------------------
.PHONY: help
help:  ## Show this help
	@printf "\n\033[1mMagento / MageOS Docker Bootstrap\033[0m\n\n"
	@awk 'BEGIN {FS = ":.*##"} \
	      /^[a-zA-Z_-]+:.*##/ { printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2 } \
	      /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)
	@echo ""

##@ Setup (run these once after cloning)
.PHONY: configure presets rebuild-config check cert ensure-cert new new-done
# From an empty checkout to a store that answers. Each step is the target
# of the same name, run in a sub-make so that the .env written by the
# first one is read by the next. Nothing is started over an httpdocs/ that
# already holds something.
NEW_STEP = $(MAKE) --no-print-directory
new:  ## New store in one go: configure (unless .env exists), up, create-project, install. Optional PRESET= PROJECT_NAME= DOMAIN= REPO= SAMPLE_DATA=yes
	@SECONDS=0; \
	leftover="$$(find httpdocs -mindepth 1 -maxdepth 1 ! -name .gitkeep -print -quit 2>/dev/null)"; \
	if [[ -n "$$leftover" ]]; then \
	    echo "✗ httpdocs/ is not empty ($$leftover): 'make new' starts from nothing, so nothing was changed." >&2; \
	    echo "  For a project that is already there: 'make up', then 'make composer-install' or 'make install'." >&2; \
	    exit 1; \
	fi; \
	if [[ -f .env ]]; then \
	    if [[ -n "$(PRESET)$(FILE)" ]]; then \
	        echo "✗ this checkout is already configured (.env), nothing was changed." >&2; \
	        echo "  'make new' without PRESET= / FILE= builds the store from that configuration;" >&2; \
	        echo "  'make configure PRESET=...' replaces it first." >&2; \
	        exit 1; \
	    fi; \
	    echo ">> using the configuration in .env"; \
	else \
	    $(NEW_STEP) configure; \
	fi; \
	$(NEW_STEP) up; \
	$(NEW_STEP) create-project; \
	$(NEW_STEP) install; \
	if [[ "$(SAMPLE_DATA)" =~ ^(yes|1|true)$$ ]]; then $(NEW_STEP) sample-data; fi; \
	NEW_MINUTES="$$(( (SECONDS + 30) / 60 ))" $(NEW_STEP) new-done

# The last lines of `make new`: a target of its own because SITE_HOST is
# only known to a make that started after .env was written.
new-done:
	@ip="$$($(HOSTS_ADDR) 2>/dev/null | tr -d '[:space:]' || true)"; \
	echo ""; \
	echo "✓ Store ready$${NEW_MINUTES:+ in about $$NEW_MINUTES min}: https://$(SITE_HOST)/   (admin: /admin, user and password are ADMIN_USER / ADMIN_PASSWORD in .env)"; \
	known=yes; \
	for host in $(ALL_HOSTS); do \
	    grep -qxF "$$ip $$host" /etc/hosts 2>/dev/null || known=no; \
	done; \
	if [[ -z "$$ip" || "$$known" == no ]]; then \
	    echo ""; \
	    echo "  One step left, so that your browser finds the domain:"; \
	    echo ""; \
	    echo "      make sethostip      (writes it into /etc/hosts, asks for your sudo password)"; \
	fi; \
	echo ""

configure:  ## Configure the stack. Interactive (Quick/Custom), or PRESET=name [PROJECT_NAME=x DOMAIN=x.local USE_NODE=yes] / FILE=path for non-interactive
	@if [[ -n "$(PRESET)" ]]; then \
	    PRESET="$(PRESET)" \
	    PROJECT_NAME="$(PROJECT_NAME)" \
	    SITE_HOST="$(DOMAIN)" \
	    USE_NODE="$(USE_NODE)" \
	    $(CONFIGURE_ENV) bash dockerimages/bin/init.sh; \
	elif [[ -n "$(FILE)" ]]; then \
	    CONFIG_FILE="$(FILE)" $(CONFIGURE_ENV) bash dockerimages/bin/init.sh; \
	else \
	    $(CONFIGURE_ENV) bash dockerimages/bin/init.sh; \
	fi

presets:  ## List the stack presets shipped under dockerimages/templates/
	@bash dockerimages/bin/init.sh --list-presets

rebuild-config:  ## Re-render compose.yaml from current .env (no questions asked)
	@bash dockerimages/bin/render-compose.sh

check:  ## Verify .env + compose.yaml exist
	@test -f .env         || (echo "✗ .env missing — run 'make configure'" && exit 1)
	@test -f compose.yaml || (echo "✗ compose.yaml missing — run 'make configure'" && exit 1)
	@echo "✓ .env + compose.yaml present"

# Shared across projects so Composer cache survives between Magento stacks.
# `docker volume create` is idempotent — silently succeeds if it already exists.
ensure-volumes:  ## Ensure external Docker volumes exist (idempotent)
	@docker volume create magento-composer-cache >/dev/null

# Where mkcert is set up on the host, keep the HTTPS certificate of the
# local domain current. A no-op everywhere else (self-signed certificate).
ensure-cert:
	@DC="$(DC)" bash dockerimages/bin/cert.sh auto

# PUBLISH_PORTS=proxy: the router all projects share has to be there before
# the web container can join its network. Nothing to do in the other modes.
ensure-router:
ifeq ($(PUBLISH_PORTS),proxy)
	@bash dockerimages/bin/router.sh ensure
endif

cert: check  ## Browser-trusted HTTPS for the local domain (needs mkcert on the host)
	@DC="$(DC)" bash dockerimages/bin/cert.sh install

##@ Container lifecycle (mirrors the original `project` script)
.PHONY: init up start stop restart kill rebuild build update logs magento-logs ps ensure-volumes ensure-cert ensure-router
init: check ensure-volumes ensure-cert ensure-router  ## Build with --no-cache and start (use after first `configure`)
	@$(DC) build --no-cache
	@$(DC) up -d --remove-orphans $(WAIT) || $(WAIT_HINT)
	$(BANNER)

up: check ensure-volumes ensure-cert ensure-router  ## Start containers (build if needed) and wait until they are ready
	@$(DC) up -d --build --remove-orphans $(WAIT) || $(WAIT_HINT)
	$(BANNER)

start: check ensure-volumes ensure-cert ensure-router  ## Start already-built containers and wait until they are ready
	@$(DC) start
	@$(DC) up -d --no-build --no-recreate $(WAIT) || $(WAIT_HINT)
	$(BANNER)

update: check ensure-volumes ensure-cert ensure-router  ## Pull newer images, rebuild on current bases, recreate what changed (keeps the DB)
	@$(DC) pull --ignore-buildable
	@$(DC) build --pull
	@$(DC) up -d --remove-orphans $(WAIT) || $(WAIT_HINT)
	@echo "✓ images are current. Old layers stay on disk until 'docker image prune'."
	$(BANNER)

stop:  ## Stop containers (keep data)
	@$(DC) stop

restart:  ## Restart all containers
	@$(DC) restart
	@echo "DONE --- All containers were successfully restarted"

kill:  ## Stop + remove containers AND volumes (destroys DB! saved to db_dumps/snapshots/auto first, SNAPSHOT=no skips)
	@$(SNAPSHOT_SH) auto kill
	@$(DC) stop
	@$(DC) down -v

rebuild: check ensure-volumes ensure-cert ensure-router  ## kill + build --no-cache + up (full reset, destroys DB! saved first like `kill`)
	@$(SNAPSHOT_SH) auto rebuild
	@$(DC) stop
	@$(DC) down -v
	@$(DC) build --no-cache
	@$(DC) up -d --remove-orphans $(WAIT) || $(WAIT_HINT)
	$(BANNER)

build: check  ## Build images (with cache)
	@$(DC) build

logs:  ## Tail logs from all containers
	@$(DC) logs -f --tail=200

magento-logs:  ## Follow Magento's own logs (var/log/system.log and exception.log)
	@tail -n 20 -F httpdocs/var/log/system.log httpdocs/var/log/exception.log

ps:  ## Show container status
	@$(DC) ps

##@ Shells
.PHONY: shell shell-root redis db
shell: check  ## Open bash inside php-fpm as www-data (default user)
	@$(PHP_EXEC) bash

shell-root: check  ## Open bash inside php-fpm as root (when you need to install something fast)
	@$(PHP_EXEC_ROOT) bash

redis: check  ## Open bash inside the redis container as root
	@$(DC) exec --user root redis bash

db: check  ## Open bash inside the database container as root
	@$(DC) exec --user root db bash

##@ Networking helpers
.PHONY: myip sethostip setdomain subnets check-images check-matrix open router router-down
# The address of the web container on the project's own network (with
# PUBLISH_PORTS=proxy it sits on the router's network as well).
WEB_IP = id="$$($(DC) ps -q web)"; [[ -z "$$id" ]] || docker inspect -f '{{range $$name, $$net := .NetworkSettings.Networks}}{{if ne $$name "magento-router"}}{{$$net.IPAddress}}{{end}}{{end}}' "$$id"
# The address the project's domains get in /etc/hosts: the web container
# itself where no port is published (PUBLISH_PORTS=no, Linux), this machine
# everywhere else (the published ports, or the router in proxy mode).
ifeq ($(PUBLISH_PORTS)-$(HOST_OS),no-linux)
    HOSTS_ADDR = { $(WEB_IP); }
else
    HOSTS_ADDR = echo 127.0.0.1
endif

myip: check  ## Print the nginx (web) container IP address
	@ip="$$($(WEB_IP))"; \
	if [[ -n "$$ip" ]]; then echo "$$ip"; else echo "✗ the web container is not running: make up" >&2; exit 1; fi

router:  ## PUBLISH_PORTS=proxy: is the shared router running, and which containers are behind it
	@bash dockerimages/bin/router.sh status

router-down:  ## PUBLISH_PORTS=proxy: remove the shared router and free ports 80 / 443 (refused while a project runs behind it)
	@bash dockerimages/bin/router.sh down

subnets:  ## List all Docker network subnets currently in use (debug subnet conflicts)
	@docker network ls -q 2>/dev/null \
	    | xargs -r docker network inspect 2>/dev/null \
	    | grep -oE '"Name": *"[^"]+"|"Subnet": *"[^"]+"' \
	    | paste -d' ' - - \
	    | sed 's/"//g; s/,//g; s/Name: //; s/Subnet: / → /' \
	    || echo "(no Docker networks or docker not running)"

check-images:  ## Query Docker Hub for available OpenSearch versions (handy when extending the matrix)
	@echo "Latest 20 tags for opensearchproject/opensearch:"
	@echo "(used to extend the matrix in dockerimages/bin/init.sh)"
	@echo ""
	@if command -v jq >/dev/null 2>&1; then \
	    curl -fsSL 'https://hub.docker.com/v2/repositories/opensearchproject/opensearch/tags?page_size=20' \
	        | jq -r '.results[] | "  \(.name)\t\(.last_updated[:10])"' \
	        | sort -V; \
	else \
	    curl -fsSL 'https://hub.docker.com/v2/repositories/opensearchproject/opensearch/tags?page_size=20' \
	        | grep -oE '"name":"[^"]+"' | head -20 | sed 's/"name":"/  /; s/"$$//' | sort -V; \
	    echo ""; \
	    echo "(install 'jq' for prettier output with timestamps)"; \
	fi

check-matrix:  ## Compare the compatibility matrix with the releases upstream publishes (for maintainers; needs python3)
	@python3 tests/check-matrix.py

open: check  ## Open the store in your browser (P=/admin for another page)
	@url="https://$(SITE_HOST)$(or $(call cli,P),/)"; \
	if command -v wslview >/dev/null 2>&1; then wslview "$$url"; \
	elif command -v xdg-open >/dev/null 2>&1; then (xdg-open "$$url" >/dev/null 2>&1 &); \
	elif command -v open >/dev/null 2>&1; then open "$$url"; \
	elif command -v explorer.exe >/dev/null 2>&1; then explorer.exe "$$url" || true; \
	else echo "!  no way to open a browser found on this machine"; fi; \
	echo ">> $$url"

sethostip: check  ## Point the project's domains (SITE_HOST, EXTRA_DOMAINS) at it in /etc/hosts (sudo required)
	@IP="$$($(HOSTS_ADDR) | tr -d '[:space:]')"; \
	    if [[ -z "$$IP" ]]; then echo "✗ couldn't read the web container's IP: is the stack up? (make up)"; exit 1; fi; \
	    for host in $(ALL_HOSTS); do \
	        line="[[:space:]]$${host//./\\.}\$$"; \
	        if grep -qE "$$line" /etc/hosts; then \
	            echo ">> $$host already in /etc/hosts: replacing its line"; \
	            sudo sed -i.bak -E "/$$line/d" /etc/hosts; \
	        fi; \
	        echo "$$IP $$host" | sudo tee -a /etc/hosts >/dev/null; \
	        echo "✓ /etc/hosts → $$IP $$host"; \
	    done

setdomain: check  ## Change the local domain (usage: make setdomain DOMAIN=newname.local)
	@if [[ -z "$(DOMAIN)" ]]; then echo "✗ usage: make setdomain DOMAIN=foo.local"; exit 1; fi
	@if [[ "$(SITE_HOST)" == "$(DOMAIN)" ]]; then \
	    echo "The domain '$(DOMAIN)' is already set."; \
	else \
	    sed -i.bak "s/^SITE_HOST=.*/SITE_HOST=$(DOMAIN)/" .env && rm -f .env.bak; \
	    bash dockerimages/bin/render-compose.sh; \
	    echo ""; \
	    echo "✓ domain updated to $(DOMAIN). Run 'make up' to apply it: the database is kept,"; \
	    echo "  no image is rebuilt and the HTTPS certificate follows the new name."; \
	    echo "  Then 'make sethostip' for /etc/hosts, and set Magento's base URLs to the new domain."; \
	fi

##@ Magento workflows
.PHONY: create-project install sample-data import-db composer-install
create-project: check  ## New Magento / MageOS project in httpdocs/, release from .env (optional REPO= PACKAGE= VERSION=)
	@$(PHP_EXEC) env \
	    CP_REPO="$(or $(call cli,REPO),$(CP_REPO))" \
	    CP_PACKAGE="$(or $(call cli,PACKAGE),$(CP_PACKAGE))" \
	    CP_VERSION="$(or $(call cli,VERSION),$(CP_VERSION))" \
	    /usr/local/bin/create-project.sh

install: check  ## Fresh Magento setup:install (uses ADMIN_*/MYSQL_* from .env)
	@$(PHP_EXEC) bash -c 'cd /var/www/html && /usr/local/bin/install.sh'

sample-data: check  ## Add Magento's sample catalog (products, categories, CMS pages) to an installed store
	@$(PHP_EXEC) test -x /usr/local/bin/sample-data.sh \
	    || { echo "✗ the php-fpm image predates this command: run 'make up' first" >&2; exit 1; }
	@$(PHP_EXEC) /usr/local/bin/sample-data.sh

import-db: check  ## Import a DB dump. Usage: make import-db [FILE=path]
	@DUMP="$${FILE:-db_dumps/latest_dbdump.sql.gz}"; \
	    test -f "$$DUMP" || (echo "✗ $$DUMP not found" && exit 1); \
	    BASENAME="$$(basename "$$DUMP")"; \
	    $(PHP_EXEC) bash -c "cd /var/www/html && n98-magerun2.phar db:import --compression=gzip /var/www/db_dumps/$$BASENAME"
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento setup:upgrade && bin/magento cache:flush'
	@echo "✓ database imported and Magento upgraded"

composer-install: check  ## Run composer install inside the php-fpm container
	@$(PHP_EXEC) bash -c 'cd /var/www/html && composer install'

##@ Day-to-day shortcuts
.PHONY: cache-flush reindex compile static-deploy purge
cache-flush: check  ## bin/magento cache:flush
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento cache:flush'

reindex: check  ## bin/magento indexer:reindex
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento indexer:reindex'

compile: check  ## setup:upgrade + setup:di:compile
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento setup:upgrade && bin/magento setup:di:compile'

static-deploy: check  ## setup:static-content:deploy -f
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento setup:static-content:deploy -f'

# Only what Magento builds again by itself; your code, media and
# configuration are not touched. A production store cannot rebuild on
# demand, so it is left alone.
purge: check  ## Delete what Magento rebuilds by itself: generated code, preprocessed and static view files, caches
	@$(PHP_EXEC) bash -c 'set -e; cd /var/www/html; \
	    if grep -qE "MAGE_MODE.*production" app/etc/env.php 2>/dev/null; then \
	        echo "✗ the store is in production mode and does not rebuild these files on demand. After a change: make compile && make static-deploy" >&2; \
	        exit 1; \
	    fi; \
	    rm -rf generated/code generated/metadata var/cache var/page_cache var/view_preprocessed; \
	    if [[ -d pub/static ]]; then find pub/static -mindepth 1 -maxdepth 1 ! -name .htaccess -exec rm -rf {} +; fi; \
	    if [[ -f app/etc/env.php ]]; then bin/magento cache:flush >/dev/null; fi; \
	    echo "✓ purged: generated/code, generated/metadata, var/cache, var/page_cache, var/view_preprocessed, pub/static; caches flushed"'

##@ Database snapshots (restore points; `kill` / `rebuild` / `clean-all` take one automatically)
.PHONY: snapshot snapshots snapshot-restore
snapshot: check  ## Save the database to db_dumps/snapshots/ (usage: make snapshot [NAME=before-upgrade])
	@$(SNAPSHOT_SH) create "$(call cli,NAME)"

snapshots:  ## List the snapshots (manual and automatic)
	@$(SNAPSHOT_SH) list

snapshot-restore: check  ## Replace the database with a snapshot (usage: make snapshot-restore NAME=<name|latest>)
	@$(SNAPSHOT_SH) restore "$(call cli,NAME)"

##@ Database utilities
.PHONY: db-export db-cli redis-flush
db-export: check  ## Export DB to db_dumps/dump-YYYYMMDD-HHMM.sql.gz
	@$(PHP_EXEC) bash -c 'cd /var/www/html && n98-magerun2.phar db:dump --compression=gzip /var/www/db_dumps/dump-$$(date +%Y%m%d-%H%M).sql.gz'

db-cli: check  ## MySQL/MariaDB shell
	@$(DC) exec db sh -c 'mysql -u root -p"$$MYSQL_ROOT_PASSWORD" $$MYSQL_DATABASE'

redis-flush: check  ## Flush all Redis databases
	@$(DC) exec redis redis-cli FLUSHALL

##@ Debugging
.PHONY: doctor
doctor:  ## Is the project ready to use? One line per check, every failed one with its repair
	@DC="$(DC)" bash dockerimages/bin/doctor.sh

# Xdebug is off unless XDEBUG=on in .env: loaded, it slows every request
# down even when nobody debugs. The php-fpm entrypoint applies the key at
# each start, so the state survives `make up` and `make rebuild`. The
# targets set the key and recreate php-fpm (no build, the database and the
# other containers are not touched).
XDEBUG_STATE = $(DC) exec -T php-fpm php -r 'echo extension_loaded("xdebug") ? "on" : "off";'
# $(1) = on | off. XDEBUG is passed on the command line because the value
# make exported from the old .env would otherwise win over the new one.
# Where container IPs are not fixed (macOS, Windows), nginx is restarted
# too: it resolves php-fpm once, at start.
define xdebug_set
if ! grep -q 'XDEBUG:' compose.yaml; then \
    echo "✗ compose.yaml predates this switch: run 'make rebuild-config && make up' first" >&2; exit 1; \
fi; \
if grep -q '^XDEBUG=' .env; then \
    sed -i.bak 's/^XDEBUG=.*/XDEBUG=$(1)/' .env && rm -f .env.bak; \
else \
    printf '\n# Xdebug in php-fpm: on | off (make xdebug-on / make xdebug-off)\nXDEBUG=$(1)\n' >> .env; \
fi; \
XDEBUG=$(1) $(DC) up -d --no-deps --no-build $(WAIT) php-fpm >/dev/null 2>&1 \
    || { echo "✗ php-fpm did not come back: see 'make logs'" >&2; exit 1; }; \
if [[ "$(HOST_OS)" != "linux" ]]; then $(DC) restart web >/dev/null 2>&1; fi; \
state="$$($(XDEBUG_STATE))"; \
if [[ "$$state" == "$(1)" ]]; then \
    echo "✓ Xdebug $(1)"; \
else \
    echo "✗ Xdebug is still $$state: the php-fpm image predates this switch, run 'make up'" >&2; exit 1; \
fi
endef

.PHONY: xdebug-on xdebug-off xdebug-status
xdebug-on: check  ## Enable Xdebug (XDEBUG=on in .env, php-fpm recreated)
	@$(call xdebug_set,on)

xdebug-off: check  ## Disable Xdebug, the default (XDEBUG=off in .env, php-fpm recreated)
	@$(call xdebug_set,off)

xdebug-status: check  ## Show current Xdebug state (ON / OFF)
	@echo "Xdebug: $$($(XDEBUG_STATE) | tr 'a-z' 'A-Z')"

##@ Tests
.PHONY: test test-full test-e2e
test:  ## Run fast smoke tests (configure + render + validate, no docker run)
	@bash tests/smoke.sh

test-full:  ## Run full smoke tests (also pulls images and brings stack up)
	@bash tests/smoke.sh --full

test-e2e:  ## Install a real store in a throwaway copy and exercise it (10-20 min; optional PRESET= REPO= KEEP=1 NEW=1 SAMPLE_DATA=yes)
	@E2E_NEW="$(call cli,NEW)" E2E_SAMPLE_DATA="$(call cli,SAMPLE_DATA)" \
	    bash tests/e2e.sh "$(or $(PRESET),mageos-latest)" "$(call cli,REPO)" "$(call cli,KEEP)"

##@ Cleanup
.PHONY: clean-all
clean-all: kill  ## kill + delete .env / compose.yaml / install flag (clean checkout)
	@rm -f .env compose.yaml httpdocs/.install-done
	@echo "✓ project reset to a clean checkout"

# ---------------------------------------------------------------------
# Your own targets: put them in Makefile.local (ignored by git). They can
# use everything defined above ($(DC), $(PHP_EXEC), the .env values) and
# show up in `make help` when they carry a "## description".
-include Makefile.local
