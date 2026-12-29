# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

A configurable Docker dev environment for Magento 2 / MageOS, controlled almost entirely via `make` targets. The user runs `make configure` once to pick their stack (Magento version, PHP, database, optional Varnish/Node), then `make init` to build and start, then day-to-day `make` commands for everything else.

The full command list is in the [README](README.md#command-reference). Run `make help` inside the repo to see them grouped and described.

## How to help — the short version

**Always check the user's state before suggesting commands.** Look for:

- Does `.env` exist? (If not, they need `make configure` first.)
- Does `compose.yaml` exist? (If not, same.)
- Does `httpdocs/` have a `composer.json`? (Determines whether they can run `make install` or need to bring code in first.)
- Are containers running? (`docker compose ps` — affects whether `make start` or `make up` is right.)

`make doctor` answers all four at once and goes on to Magento itself: run it first when something does not work. It only reads (with Varnish it cleans the page cache once; one test mail goes through Mailpit and is deleted), and every `✗` line carries the command that repairs it.

**Choose the least destructive command that solves the problem.** This stack has commands that wipe the database (`make kill`, `make rebuild`, `make clean-all`). Never run those without explicit user confirmation, even when they would technically fix an issue.

**Prefer `make` targets over raw `docker compose` calls.** The Makefile encodes assumptions (working directory, user inside container, env vars). Calling Docker directly often skips those.

## Common user requests and how to handle them

### "Set up a new Magento project"

Walk through one of the three scenarios in [docs/INSTALL.md](docs/INSTALL.md), depending on what they have:

1. **Nothing yet, want fresh install** → Scenario A (fresh Magento) or B (fresh MageOS). Ask which platform; if unsure, MageOS is friendlier (no Adobe Marketplace credentials). One command does it all: `make new PRESET=<preset> PROJECT_NAME=<name> [DOMAIN=] [REPO=] [SAMPLE_DATA=yes]` (configure unless `.env` exists, up, create-project, install; it refuses an `httpdocs/` that is not empty, and `PRESET=` over an existing `.env`), then `make sethostip`. Step by step, the code comes from `make create-project` (repository, package and version from `.env`; `REPO=` / `PACKAGE=` / `VERSION=` override), then `make install`. For Magento without Marketplace keys: `make create-project REPO=https://mirror.mage-os.org/`.
2. **They have a Git repo already** → Scenario C (clone existing). Make sure they put it in `httpdocs/` directly, not in a subfolder.
3. **They have a DB dump too** → After Scenario C, run `make import-db FILE=path/to/dump.sql.gz`.

### "I want products to test with" / sample data

`make sample-data` on an installed development store (5-10 minutes, safe to repeat), or `SAMPLE_DATA=yes` on `make new`. It runs `sampledata:deploy`, moves the downloadable products' files to where the installer looks for them, synchronises the media gallery, then `setup:upgrade`, reindex and cache flush. It stops on a store in production mode. With code from `repo.magento.com` it lends the Marketplace keys of the container's Composer home to `var/composer_home/auth.json` for the download and removes them again; never tell the user to copy keys into the project by hand for this.

### "Set this up without answering 8 questions"

Three options, in order of how scripted the setup needs to be:

1. **Quick wizard** — `make configure` opens with a Quick / Custom menu. Quick lists the shipped presets (`make presets` for the list) and only asks for project name + Node. Inside the preset menu, picking *Custom* falls through into the original 8-question wizard. Best for first-time users.
2. **Preset bypass** — `make configure PRESET=magento-latest [PROJECT_NAME=foo DOMAIN=foo.local USE_NODE=no]`. Skips the menu entirely; with all three optional vars set, no prompts at all. The preset lives at `dockerimages/templates/<name>.env` and gets validated against the compatibility matrix exactly like a `FILE=` config would.
3. **Full file** — `make configure FILE=path/to/answers.env` reads the same keys the interactive flow asks for. `tests/fixtures/minimal.env` is a working template. Required keys: `PROJECT_NAME`, `SITE_HOST`, `FLAVOUR`, `MAGENTO_VERSION`, `PHP_VERSION`, `DB_ENGINE`, `DB_VERSION`, `OPENSEARCH_VERSION`, `USE_VARNISH`, `USE_NODE`.

Use 1 for hand-on-keyboard work, 2 for "I know which preset I want", 3 for CI fixtures.

### "It's not loading at https://example.local"

Start with `make doctor`: it covers steps 1-4 and names the repair. Its checks stop at the first one the later ones depend on, so repair from the top and run it again. By hand, or when it finds nothing, diagnose in this order:

1. `make ps` — are containers up?
2. `make myip` — does it return a valid IP?
3. Run `make sethostip`: it writes the project's domains into `/etc/hosts` (the web container's IP with `PUBLISH_PORTS=no`, `127.0.0.1` otherwise). Most "domain not loading" issues are missing hosts entries.
4. Check `make logs` for the `web` container.
5. If nginx logs say `host not found in upstream "varnish"` after a `make start`, that's a known race condition fixed in newer versions — see if they're on an old checkout.
6. `503 Backend fetch failed` for the first 15-25 seconds after `make up` / `make start` / `make install`, then fine: an old checkout whose `dockerimages/config/varnish/default.vcl` still has a `.probe` block. Current versions ship without the probe (a single-backend dev stack gains nothing from it). Fix: update the checkout, then `docker compose restart varnish`. Do not re-add the probe.
7. If the user is *changing* the domain (not just first setup): `make setdomain DOMAIN=newname.local` rewrites `.env` and re-renders `compose.yaml`; `make up` applies it (no rebuild, DB kept, certificate re-issued), then `make sethostip`. Magento's base URLs are theirs to change.
8. `localhost:8080` / `:8025` / `:3300` do not answer but the site does: `PUBLISH_PORTS=no` in `.env` (the default for new Linux setups; the services answer on their container IPs) or `PUBLISH_PORTS=proxy` (ports of the project's own, from `20000 + DOCKER_SUBNET_BASE * 10`). `make up` prints the addresses. See "Port is already allocated" below.
9. Home page is a bare nginx `404 Not Found` right after `make install`, with Varnish enabled: an old checkout whose VCL cached nginx's own 404 from before the code was there. Fix: update the checkout, `docker compose restart varnish`.
10. `make up` fails with `container ...-varnish-1 exited (2)`, or a 502 with the varnish container stopped: an old checkout where Varnish started next to `web` instead of after it, and sometimes loaded its VCL before the name `web` resolved. `make up` again usually works; the fix is to update the checkout and `make rebuild-config`. In `render-compose.sh` varnish must keep `web` in `depends_on`, and `web` must never depend on varnish.
11. Browser certificate warning: expected with the self-signed certificate. `make cert` (needs mkcert on the host) replaces it with a trusted one. Never suggest disabling certificate checks.

### "Port is already allocated" / "I want two projects running"

Linux only. Set `PUBLISH_PORTS=no` in the `.env` of each project, then `make rebuild-config && make up`: no host ports are published, every service answers on its container IP (`10.10.<DOCKER_SUBNET_BASE>.N`: db .2, web .4, mailpit .8, phpMyAdmin .9, varnish .10, rabbitmq .11), and the domain in `/etc/hosts` points at the web container (`make sethostip`). `make configure` writes `no` by default on Linux with a native Docker engine; a `.env` without the key means `yes`. On macOS / Windows / WSL / Docker Desktop / rootless Docker container IPs are not reachable from the host: there only one project with `PUBLISH_PORTS=yes` can run at a time (`make stop` the other), or the projects run behind the shared router (next section).

### "Two projects at once on macOS / Windows / WSL" (`PUBLISH_PORTS=proxy`, experimental)

One nginx container per machine (`magento-router`, `dockerimages/bin/router.sh`) takes `127.0.0.1:80` and `:443` for every project in this mode and passes each connection to the web container that carries the requested domain as an alias on the network `magento-router` (HTTPS untouched, by SNI, so each project keeps its certificate). The project publishes neither port; its other services get `localhost:<20000 + DOCKER_SUBNET_BASE * 10 + n>` (db 0, phpMyAdmin 1, Mailpit 2, SMTP 3, Varnish 4, RabbitMQ UI 5, AMQP 6, Vite 7; `make up` prints them). To switch a project: `PUBLISH_PORTS=proxy` in `.env`, on macOS / Windows also a `DOCKER_SUBNET_BASE` of its own (5, 10, 15, ...), then `make rebuild-config && make up` and `make sethostip` (writes `127.0.0.1`). `make router` shows the router and who is behind it; `make router-down` removes it (refused while a project runs behind it). Tested on Linux only: say so when a Mac or Windows user asks, and never make it a default.

- `make up` stops with "the router could not start: it needs ports 80 and 443": a project with `PUBLISH_PORTS=yes` or a web server on the host holds them (the message carries Docker's line). Docker Desktop for Mac 4.88 and earlier binds the two ports only with "Allow privileged port mapping" on (Settings > Advanced); 4.97 and later needs nothing.
- "DOCKER_SUBNET_BASE=N is also the number of the project ...": two projects would get the same host ports. Set the number the message names (Linux: a free one from `make subnets`), then `make rebuild-config && make up`.
- "the domain ... is already served by the running project ...": a domain belongs to one running project. `make stop` the other, or `make setdomain DOMAIN=...`.
- The browser shows "router: no running project answers for ...": that project is not up (`make up` in its folder), or the domain is not one of its `SITE_HOST` / `EXTRA_DOMAINS`.
- `docker compose up` by hand fails with "network magento-router declared as external, but could not be found": the router's network does not exist yet. `make up` creates it.
- `make doctor` has a `router` check for all of this.
- Never add a project's domain to `dockerimages/config/router/nginx.conf`, never give the router the Docker socket, and never remove the `magento-router` network by hand (stopped containers refer to it).

### "I lost my database" / "undo that"

`make kill`, `make rebuild`, `make clean-all` and `make snapshot-restore` save the database to `db_dumps/snapshots/auto/` before they touch it (unless the user passed `SNAPSHOT=no`). `make snapshots` lists what exists; `make snapshot-restore NAME=<name>` brings one back (the stack must be up: `make up` first). `NAME=latest` means the newest *manual* snapshot. Before a risky step, suggest `make snapshot NAME=...` yourself.

### "No mail arrives" / "where is MailHog"

Mailpit replaced MailHog (same ports, UI on 8025; the `mailhog` hostname still resolves). Inside php-fpm `/usr/sbin/sendmail` is msmtp and hands everything to `mailpit:1025` (`/etc/msmtprc`). Check: `docker compose exec -T -u www-data php-fpm php -r 'var_dump(mail("a@example.com","t","b"));'`, then the Mailpit UI. If `mail()` returns `false`, check that the php-fpm image is current (`docker compose exec -T php-fpm ls -l /usr/sbin/sendmail` must point at msmtp); `make up` rebuilds an older one.

### "The admin asks for a second factor"

By design on MageOS, not a fault. `make install` switches the admin two-factor login off only on a stock Magento (where both `Magento_TwoFactorAuth` and `Magento_AdminAdobeImsTwoFactorAuth` exist). Everywhere else it stays on, a decision of the maintainer (December 2026): from MageOS 4.x `MageOS_PasskeyAuth`, the passkey login of customer accounts, depends on the two-factor module and goes off with it. The last lines of `make install` say which state the store is in.

- First login: the set-up mail is in Mailpit.
- The user wants it off: ask first, name the passkey consequence on MageOS 4.x, then disable the modules together, exactly those that are enabled (`bin/magento module:status --enabled | grep -E 'TwoFactorAuth|PasskeyAuth'`): `bin/magento module:disable <names> && bin/magento setup:upgrade`. One unknown name makes the whole command fail.
- Never make `install.sh` switch it off on MageOS, and never hide a failure of that step again (`|| true` is what kept this unnoticed until 1.5.1).

### "Varnish is enabled but nothing is cached" / "cache:flush does not purge Varnish"

Magento has to know about Varnish: `bin/magento config:show system/full_page_cache/caching_application` must print `2`, and `app/etc/env.php` needs `http_cache_hosts` (`varnish:80`). `make install` sets both when `USE_VARNISH=yes`. A store installed with 1.5.1 or older, or one whose database came from a dump, lacks them:

```bash
bin/magento setup:config:set --no-interaction --http-cache-hosts=varnish:80
bin/magento config:set system/full_page_cache/caching_application 2
bin/magento cache:flush
```

If the settings are right and purges still do nothing: `docker compose exec -T varnish varnishadm backend.list`, and the `purge` ACL in `default.vcl` must cover php-fpm.

### "Every page is slow on Linux, worse with a VPN"

`docker compose exec -T php-fpm getent hosts host.docker.internal` prints nothing: a checkout of 1.5.1 or older. Xdebug looks for the IDE under that name on every PHP run (the `XDEBUG_CONFIG` variable of the container starts a session each time), and a name that does not resolve costs a failed lookup per request. Fix: update the checkout, `make rebuild-config && make up`. In `render-compose.sh` php-fpm must keep `host.docker.internal:host-gateway` in `extra_hosts` on every host OS. `make xdebug-off` is the other way out when no debugger is needed.

### "I edited the VCL and nothing changed"

Varnish reads `dockerimages/config/varnish/default.vcl` once, at start. `docker compose restart varnish` loads an edit (the cache is emptied). `make rebuild-config && make up` does the same: the generated `compose.yaml` carries the file's checksum as a label, so a changed VCL recreates the varnish container and an unchanged one does not.

### "The site redirects to the live domain" / "I cannot log in after importing a dump"

A database that came from another place keeps that place's addresses. `make doctor` lists them under `base-url` (base URLs of every scope, the cookie domain, also when `app/etc/env.php` pins them) with the commands: `bin/magento config:set web/unsecure/base_url https://<SITE_HOST>/`, the same for `web/secure/base_url`, `bin/n98 config:store:delete web/cookie/cookie_domain --all`, then `make cache-flush`. It reports two more leftovers of a dump: a search host that is not `opensearch`, and a Magento set to send mail through a real SMTP server (`mail-settings`: repair that one before anything triggers a mail).

### "A second store view / website on its own domain" (multi-store)

`EXTRA_DOMAINS` in `.env`: comma separated, no spaces, each entry `domain[:code[:store|website]]` (`EXTRA_DOMAINS=de.shop.local:german,b2b-shop.local:b2b:website`). Then `make rebuild-config && make up` and `make sethostip`. nginx serves the domains and sets `MAGE_RUN_CODE` / `MAGE_RUN_TYPE` per domain (both vhosts, so with Varnish too), the certificate names them, php-fpm resolves them. The store view or website must exist in Magento and its base URL must be the domain: `bin/magento config:set --scope=stores --scope-code=<code> web/unsecure/base_url https://<domain>/`, the same for `web/secure/base_url`, then `make cache-flush`. `make doctor` checks all of it under `extra-domains`. The full steps are in [docs/INSTALL.md](docs/INSTALL.md#more-domains-multi-store).

- The new domain redirects to the first one: the base URL of that store view is missing (the commands above).
- `make rebuild-config` stops with "EXTRA_DOMAINS in .env": the message names the entry and the rule it breaks.
- Never edit the nginx vhost templates for one project's domains, and never tell the user to set `MAGE_RUN_CODE` in `pub/index.php`.

### "I want to add a service / a port / an environment variable"

`compose.override.yaml` next to `compose.yaml`: Docker Compose merges it on every command, `make rebuild-config` does not touch it, git ignores it. `make up` applies it. Never put such changes into `compose.yaml` or into `render-compose.sh` for one project.

### "Everything is stale" / "clear the generated files"

`make purge` deletes only what Magento rebuilds by itself (`generated/code`, `generated/metadata`, `var/cache`, `var/page_cache`, `var/view_preprocessed`, the content of `pub/static` except `.htaccess`) and flushes the caches. It refuses a store in production mode, which cannot rebuild on demand: there it is `make compile && make static-deploy`. Do not run a hand-written `rm -rf` in `httpdocs/` instead.

### "I changed `.env` and now things don't work"

`compose.yaml` is generated from `.env`. After editing `.env`, they must run:

```bash
make rebuild-config       # regenerates compose.yaml
make stop && make up      # picks up the new compose
```

Never edit `compose.yaml` directly — it gets overwritten.

### "Permission denied in httpdocs" / files owned by the wrong user

`www-data` in php-fpm, the `nginx` worker and `node` are remapped at image build time to `HOST_UID` / `HOST_GID` from `.env` (captured by `make configure` from the user running it; fallback `1000:1000` for root or native Windows). Diagnose:

1. `grep HOST_ .env` vs `id -u; id -g` on the host. Missing keys mean an old `.env`: re-run `make configure` or add them, then `make rebuild-config` and `docker compose build php-fpm web nodejs`.
2. `docker compose exec -T php-fpm id www-data` must print the host ids. If not, the image predates the `.env` change: rebuild it.
3. Files already owned by the wrong uid on the host: one-time `sudo chown -R $(id -u):$(id -g) httpdocs` on the host. Never chown from inside the container and never recommend `chmod -R 777`.

### "Xdebug doesn't connect"

Xdebug 3 is installed but off by default (`XDEBUG=off` in `.env`): loaded, it slows every request down. First check `make xdebug-status`; `make xdebug-on` loads it (sets the key, recreates php-fpm). While it is on, every request and every command-line run looks for the IDE on port 9001 (`XDEBUG_CONFIG` in the container starts a session each time), so no trigger is needed. Common fixes:

- IDE must listen on **9001** (not the default 9003).
- Path mapping: `httpdocs/` on host → `/var/www/html` in container.
- Server name in PhpStorm: `${SITE_NAME}Docker` (capitalised project name + "Docker"). Check `.env` for `SITE_NAME`.
- `make xdebug-on` fails with "compose.yaml predates this switch" or "the php-fpm image predates this switch": a checkout updated from 1.5.x. `make rebuild-config && make up`, then again.
- Done debugging: `make xdebug-off`. Never suggest leaving it on "just in case": it costs about 40% of every page on a test store.

### "composer create-project fails: affected by security advisories"

Not a stack bug. Composer 2.9+ refuses package versions with a known security advisory, and every release of the matrix except MageOS 4.2.0 pins at least one (predis 2.x on Magento 2.4.9 and MageOS 3.x / 4.0 / 4.1, jwt-framework on 2.4.8 and MageOS 2.3, more on 2.4.6 / 2.4.7). Only fresh resolutions are hit (`create-project`, `require`, `update`); `composer install` from a lock file, `make install` and `make composer-install` are not.

1. One-off: add `--no-blocking` to the `composer create-project` command.
2. `composer audit` to list the affected packages.
3. Per project: `composer config --json policy.advisories.ignore '["predis/predis"]'` (package names from step 2), so later `require` / `update` keep working.

Never recommend `policy.advisories.block: false` or a permanent `COMPOSER_NO_BLOCKING=1`: that also lets through advisories in third-party modules. Details and the per-release list are in [docs/INSTALL.md](docs/INSTALL.md#composer-refuses-to-install-security-advisories).

### "setup:install / import-db fails: error 1419, SUPER privilege, binary logging"

MySQL only (MariaDB has no binary log by default). An old checkout whose `dockerimages/config/database/server.cnf` lacks `skip-log-bin`: the `magento` user may not create triggers or functions while MySQL writes a binary log. Fix: update the checkout, then `docker compose restart db` (the file is mounted). Do not hand the user SUPER and do not suggest importing as root to get around it.

### "The php-fpm build takes forever" / "Composer in the container is old"

The php-fpm Dockerfile has two stages: `base` (PHP, extensions, Composer, n98; minutes) and `final` (helper scripts + UID/GID remap; seconds). The generated `compose.yaml` sets `pull: true` on the php-fpm build, so every `make up` / `make build` checks the registry and rebuilds what moved upstream: seconds for a new Composer, the whole `base` stage when the PHP image was republished. That is also why a `make up` can suddenly compile for minutes.

- Old Composer in the container: the generated files predate 1.5.1 (no `pull: true`, no `COMPOSER_VERSION`) or `COMPOSER_VERSION` is pinned in `.env`. Fix: `make rebuild-config && make up` (keeps the DB).
- Offline: `make up` fails at "load metadata". Use `make start` (no build).
- Never drop `pull: true` to speed things up: Docker then prefers tags already in the local image store, however old (a `composer:2` pulled months ago ends up in the image).

`PREBUILT_IMAGES=yes` in `.env` (then `make rebuild-config`) skips the local `base` build by starting from the published image. It needs `PREBUILT_PHP_IMAGE=<repository>` until the bootstrap's own images are published.

### "Subnet conflict / can't start the network"

The bootstrap auto-detects a free `10.10.X.0/24` subnet at `make configure` time, but conflicts can appear later (a VPN comes up, another project starts using the same range). Fix:

```bash
make subnets             # see which subnets are taken
# edit DOCKER_SUBNET_BASE in .env (any value 5–250 works)
make rebuild-config
make stop && make up
```

### "I want to upgrade Magento / change PHP version"

Edit `.env`:
- `MAGENTO_VERSION=2.4.9` (must be in the matrix — see `MAGENTO_VERSIONS` in `dockerimages/bin/init.sh`)
- For MageOS, valid `MAGENTO_VERSION` values are the MageOS release numbers (see `MAGEOS_VERSIONS`): `4.2.0` (current, the only upstream-supported one, and the only release Composer installs without an advisory override), `4.1.0` / `4.0.0` (same Magento 2.4.9 base and same spec, EOL since 4.2.0), `3.6.0` down to `3.0.0` (Magento 2.4.9 rebuild, EOL since 4.0.0, same spec as 4.x), `2.3.0` (final 2.x, tracks 2.4.8-p5), `2.2.x` (2.4.8-p4), `2.1.0` / `2.0.0` (2.4.8-p3).
- `PHP_VERSION=8.5` (must be allowed for that Magento release; 2.4.9 certifies 8.5 only, 8.4 is upgrade-only)
- `OPENSEARCH_VERSION=3.10.1` (must be allowed for that Magento release; Adobe recommends the latest 3.x minor)
- `HOST_UID` / `HOST_GID` (host user ids the container users are remapped to; change needs `docker compose build php-fpm web nodejs`)
- `XDEBUG=off|on` (whether php-fpm loads Xdebug; `make xdebug-on` / `make xdebug-off` edit it and recreate php-fpm. A `.env` without the key means `off`)
- `ADMIN_USER` / `ADMIN_PASSWORD` / `ADMIN_EMAIL` / `ADMIN_FIRSTNAME` / `ADMIN_LASTNAME` (the admin `make install` creates; read from the php-fpm container, so `make up` after an edit and before the install. They do nothing to a store that is already installed: there use `bin/magento admin:user:create`)
- `PUBLISH_PORTS=no|yes|proxy` (host ports; `no` is Linux only and lets several projects run at once; `proxy` does the same on every OS through the shared router, experimental; any other value stops the render)
- `EXTRA_DOMAINS=de.shop.local:german,...` (more domains for store views / websites, see the multi-store section above; needs `make rebuild-config && make up`, then `make sethostip`)
- `USE_RABBITMQ=yes` + `RABBITMQ_VERSION=4.3` (optional message queue service; `make install` wires it, an installed project needs `bin/magento setup:config:set --amqp-host=rabbitmq --amqp-port=5672 --amqp-user=magento --amqp-password=magento --amqp-virtualhost=/`)
- `SNAPSHOT=no` / `SNAPSHOT_KEEP=5` (automatic database snapshots before destructive commands: off / how many to keep)
- `N98_VERSION=auto` (n98-magerun2 release baked into php-fpm; `auto` pins 9.5.1 on PHP 8.1 because n98 10.x needs PHP 8.2+, latest elsewhere)
- `COMPOSER_VERSION=2` (tag of the official `composer` image baked into php-fpm; `2` follows the latest 2.x so rebuilds pick up Composer security releases. Never pin a minor by default: fixes only land on the newest minor and on the 2.2 LTS. Pin `2.2` or an exact version only for a project that needs it)
- `PREBUILT_IMAGES=no` (`yes` starts php-fpm from the published base image and builds only the host-specific layer; a pinned `COMPOSER_VERSION` / `N98_VERSION` falls back to a local build; `PREBUILT_PHP_IMAGE` overrides the repository. The bootstrap's own repository is not published yet, so the default stays `no`)
- `CACHE_ENGINE=valkey` (Adobe default since 2.4.6-p11). Use `redis` only for legacy patches; 2.4.9 forces Valkey (Adobe dropped Redis). The Docker service name stays `redis` in both cases so existing `app/etc/env.php` keeps working.
- `DB_ENGINE=mariadb` — MySQL was dropped from Adobe's certified matrix on 2.4.6 / 2.4.7 after the MySQL 8.0 EOS (30 Apr 2026); 2.4.8 and 2.4.9 keep MySQL 8.4 only. The wizard auto-skips the question on releases where MySQL is unavailable. 2.4.9 on-prem lists MariaDB 12.3 (11.8 kept from the Cloud table).

Then:

```bash
make rebuild-config
make rebuild               # destroys DB, rebuilds images
# or, to keep DB:
docker compose build --no-cache php-fpm
make stop && make up
```

Always remind the user that `make rebuild` drops the database. It saves an automatic snapshot first (`make snapshot-restore NAME=...` after the rebuild brings the data back, same engine and a version that is not older), but still ask before running it.

## Things to never do without confirmation

| Command | Why dangerous |
|---|---|
| `make kill` | Removes containers AND volumes: DB is gone (an automatic snapshot is taken first, which is a safety net, not a licence). |
| `make rebuild` | Same — wipes DB before rebuilding. |
| `make clean-all` | Wipes DB + deletes `.env` and `compose.yaml`. |
| `make snapshot-restore` | Replaces the current database with the snapshot. |
| Any of the above with `SNAPSHOT=no` | Skips the automatic snapshot: nothing to go back to. |
| `make new` over a project | It refuses an `httpdocs/` that is not empty and a `PRESET=` over an existing `.env`. Never empty `httpdocs/` or delete `.env` to get past that: ask what the user wants to keep. |
| `make test` / `make test-full` in a configured checkout | `tests/smoke.sh` deletes `.env` and `compose.yaml` in the repo root as it goes. It refuses to start there; never pass `SMOKE_OVERWRITE=1` for the user. `make test-e2e` is the safe one: it works on a throwaway copy. |
| `rm` anywhere in `httpdocs/` | That's the user's actual code. |
| `rm` anywhere in `db_dumps/` | Their backups. |
| Editing `compose.yaml` directly | Overwritten on next `make rebuild-config`. |

For each of these, ask explicitly: "This will [destroy X]. Are you sure?"

## Things you can do freely

- `make shell` / `make shell-root` — drops into the php-fpm container.
- `make cache-flush`, `make reindex`, `make compile`, `make static-deploy` — Magento maintenance.
- `make logs`, `make magento-logs`, `make ps`, `make myip`, `make subnets`, `make router`: read-only inspection.
- `make doctor`: the readiness check (see above for the two traces it leaves).
- `make purge`: generated files and caches of a development store, nothing of the user's.
- `make open`: opens the store in the user's browser, so only when they ask to see it.
- `make db-export`, `make snapshot`, `make snapshots`: *create* / list dumps (additive, never destructive).
- `bin/magento`, `bin/composer`, `bin/n98`: host wrappers that run inside php-fpm (same effect as `make shell` + the command).
- `make update`: pulls newer images and recreates the containers that changed; keeps the DB, but restarts services, so say so first.
- `make composer-install` — re-runs composer; idempotent.

## Testing changes

The repo has its own smoke test harness for the bootstrap itself (not for the user's Magento code):

- `make test` — fast: runs `tests/smoke.sh`, which renders `compose.yaml` from each fixture in `tests/fixtures/` (`minimal.env`, `full-stack.env`, `mageos.env`, `mageos-3.env`, `mageos-4.env`, `magento-249.env`, `valkey.env`) and validates the YAML. Requires `pyyaml`. Takes seconds.
  It also checks that `PREBUILT_IMAGES=yes` points the php-fpm build at `<repository>:<php>`, that a pinned Composer / n98 version falls back to the local `base` stage, that `make configure` over an existing `.env` re-derives the cache / Varnish tags from the matrix, that every core service has a healthcheck, that `PUBLISH_PORTS=no` leaves no host port, that php-fpm gets `host.docker.internal`, the admin keys, `USE_VARNISH` and `XDEBUG` (off in a new `.env`), that `EXTRA_DOMAINS` reaches nginx and php-fpm and a malformed value stops the render, that `PUBLISH_PORTS=proxy` renders the router network, the aliases and the per-project ports and survives a host that is not Linux, and that `make new` runs its steps in order and refuses a configured checkout or a non-empty `httpdocs/` (Docker Compose is replaced by a recorder there, nothing is started).
- `make test-full`: `make test` plus actually `docker compose up --wait`-ing each fixture (healthchecks must pass), curl-ing the stack and creating a trigger as the database user (the MySQL binary-log regression), resolving `host.docker.internal` in php-fpm, switching Xdebug on and off with the two targets, and (fixtures `full-stack.env` and `magento-249.env`, which carry `EXTRA_DOMAINS`) asking nginx for each extra domain and comparing the run code PHP receives, behind Varnish and without it. One more scenario starts `full-stack.env` with `PUBLISH_PORTS=proxy` through `make up` and asks for every domain from the host, through the router (skipped when port 80 or 443 of the machine is taken; a router that was already there is used and left alone). Takes minutes; needs Docker. CI runs this on `main` pushes only.
- `make test-e2e [PRESET=mageos-latest] [REPO=...] [KEEP=1] [NEW=1] [SAMPLE_DATA=yes]`: `tests/e2e.sh`: copies the checkout to a temp folder, then configure, up, create-project, install (`NEW=1`: all four through `make new`) and about 30 checks on a real store (`SAMPLE_DATA=yes` adds the sample catalog and four checks on it) (HTTP, admin login with an admin of its own, search, cache, sessions, mail, Varnish as `make install` left it, a second store view on a domain of its own through `EXTRA_DOMAINS`, wrappers, snapshots). 10-20 minutes, needs network. Not in CI. Magento presets need Marketplace keys or `REPO=https://mirror.mage-os.org/`. `PUBLISH_PORTS=proxy make test-e2e` runs the store behind the router; two such runs with different `E2E_PROJECT` values at once are the test of the proxy mode.

CI (`.github/workflows/smoke.yml`) runs three jobs on every push/PR:
1. **fast** — `make test`
2. **shell-lint**: `shellcheck` on every script (`init.sh`, `render-compose.sh`, `snapshot.sh`, `cert.sh`, `doctor.sh`, `router.sh`, `install.sh`, `create-project.sh`, `sample-data.sh`, `user-sudoers`, the two entrypoints (`docker-entrypoint.sh` of php-fpm, `entrypoint.sh` of nginx), the `bin/` wrappers, `smoke.sh`, `e2e.sh`). A new script must be added to that list.
3. **full** — `make test-full` (main only)

`make check-matrix` (`tests/check-matrix.py`, python3 standard library, needs network) compares the matrix with the product packages published on `repo.mage-os.org` and `mirror.mage-os.org`: `ERROR` for a PHP version a release does not accept or a release that does not exist, `NEW` for a stable release the matrix does not know, `note` for the rest. `.github/workflows/matrix.yml` runs it every Monday; a red run means the matrix needs a look, not that something is broken for users.

A fourth workflow, `.github/workflows/publish-images.yml`, builds the php-fpm `base` stage for PHP 8.1-8.5 (amd64 + arm64) with Docker's `docker/github-builder` reusable workflow and pushes it to Docker Hub: weekly, on a Dockerfile change, or manually. It is skipped until the `DOCKERHUB_USERNAME` repository variable exists. Actions are pinned by commit SHA; keep the `# vX.Y.Z` comment in step when bumping.

If you edit any bash script, run `shellcheck` locally before reporting the change complete. No local binary? Use the upstream image: `docker run --rm --network none -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:stable <files>`. Scripts use `set -euo pipefail`: keep them strict.

## Files that matter

| File | Purpose | When to touch |
|---|---|---|
| `.env` | All configuration | When user wants to change PHP / Magento / DB versions, domain, subnet. |
| `compose.yaml` | Generated Docker Compose definition | Never directly. Always via `.env` + `make rebuild-config`. |
| `httpdocs/` | The user's Magento code | When bringing code in. |
| `db_dumps/` | DB import/export location | When importing a dump. |
| `dockerimages/config/php-fpm/users/.bashrc` | Aliases mounted live into the container | When adding/changing aliases. No rebuild needed. |
| `dockerimages/config/php-fpm/users/.bash_history` | Persistent shell history. | Don't edit — it grows naturally. |
| `dockerimages/bin/init.sh` | Configurator (compatibility matrix `MAGENTO_VERSIONS` + `MAGEOS_VERSIONS` lives here; MageOS 4.x and 3.x track Magento 2.4.9, 2.x tracks 2.4.8) | Only for adding new Magento / MageOS versions. Adobe ships no new `-pN` between annual May drops, so Magento keys change rarely; MageOS adds a release every month or two. A new PHP version, Magento line or MageOS major also goes into the version badges at the top of `README.md` (they are static). |
| `dockerimages/config/php-fpm/Dockerfile` | Two stages: `base` (host-independent, published by CI, ends with an extension self-test) and `final` (helper scripts + `www-data` remap). `BASE_IMAGE` picks the local `base` stage or a published image. | PHP extensions, Composer / n98 handling. Anything host-specific belongs in `final`, never in `base`. |
| `dockerimages/bin/snapshot.sh` | Database snapshots: `create`, `auto` (before destructive commands), `restore`, `list`. Dumps run inside the db container, so MariaDB and MySQL share one code path. | Snapshot behaviour. Keep the rule that a failed automatic snapshot stops the destructive command. |
| `dockerimages/bin/doctor.sh` | `make doctor`: runs on the host, reads Magento's state with one PHP script piped into php-fpm (`FACT name=value` lines, no jq). | A new check needs a repair line that is a command, and a case in the tests (`tests/smoke.sh` full mode for the stack part, `tests/e2e.sh` for a working store). A check that can fail on a healthy project must be a note (`·`), not a failure. |
| `dockerimages/bin/cert.sh` + `dockerimages/config/nginx/certs/` | mkcert certificate for the local domain (`make cert`, and quietly on `make up` where mkcert is set up). The web container's `entrypoint.sh` picks `server.crt` when it covers `SITE_HOST`, else creates `selfsigned.crt` in the same folder. | Certificate handling. The folder's content is git-ignored. |
| `dockerimages/bin/router.sh` + `dockerimages/config/router/nginx.conf` | The shared router of `PUBLISH_PORTS=proxy`: `ensure` (called by `make up` / `start` / `init` / `update` / `rebuild` in that mode; also refuses a port base or a domain another project has), `status`, `down`. The configuration is copied into the container, which carries its version as a label. | Router behaviour. Raise `VERSION` in `router.sh` with every change of `nginx.conf` or of the `docker create` line, or running routers keep the old one. The configuration must stay free of anything project-specific. |
| `bin/magento`, `bin/composer`, `bin/n98`, `bin/_container` | Host wrappers that exec into php-fpm as `www-data`, mapping the current folder under `httpdocs/`. | When adding a wrapper. |
| `Makefile.local` | The user's own targets, included when present, git-ignored. | Project-specific or personal targets belong here, not in the Makefile. |
| `dockerimages/config/opensearch/Dockerfile` | Thin layer over the official OpenSearch image that installs `analysis-icu` / `analysis-phonetic` (the official image has no env hook for plugins). | Only if Magento's required plugin list changes. |
| `dockerimages/templates/*.env` | Curated stack presets surfaced by `make presets` / `make configure PRESET=…` | When adding a new shipped preset, or after a matrix change that invalidates an existing preset. `tests/smoke.sh` re-validates every preset against the matrix on each run. |

## Useful diagnostic commands

```bash
make ps                                          # what's running
make myip                                        # nginx container IP
make subnets                                     # all docker network subnets
docker compose logs --tail=50 <service>          # specific service logs
make shell                                       # drop into php-fpm
docker compose exec -T php-fpm php -v            # PHP version inside container
docker compose exec -T php-fpm php -m            # PHP modules
make check-images                                # query Docker Hub for OpenSearch tags (matrix extension)
```

## Conventions and assumptions

- The user's host OS is auto-detected. On macOS / Windows, static container IPs are skipped (Docker Desktop doesn't honour them); on Linux, each service gets a fixed IP in `10.10.X.0/24`.
- Magento root must be directly in `httpdocs/`, not in a subfolder.
- DB dumps go in `db_dumps/`. The default name `latest_dbdump.sql.gz` is convention; any path can be passed via `FILE=`.
- The stack assumes Compose v2 (`docker compose ...`, two words). The Makefile auto-detects v1 fallback but v2 is preferred.
- Service URLs (shown by the `make up` banner): site at `https://${SITE_HOST}/`. With `PUBLISH_PORTS=yes`: phpMyAdmin `http://localhost:8080`, Mailpit (test emails) `http://localhost:8025`, Varnish `http://localhost:8081`, RabbitMQ UI `http://localhost:15672`, Node/Vite HMR `http://localhost:5173`, database `localhost:3300`. With `PUBLISH_PORTS=no` (Linux): the same services on `10.10.<DOCKER_SUBNET_BASE>.N` (phpMyAdmin `.9`, Mailpit `.8:8025`, Varnish `.10`, RabbitMQ `.11:15672`, Node `.7:5173`, database `.2:3306`). With `PUBLISH_PORTS=proxy`: on `localhost`, ports `20000 + DOCKER_SUBNET_BASE * 10 + n` (database 0, phpMyAdmin 1, Mailpit 2, Varnish 4, RabbitMQ 5, Node 7).
- `make up` / `make start` / `make init` return only when db, cache, OpenSearch, php-fpm and Mailpit report healthy (up to 5 minutes). A failure there names the unhealthy service: look at `make logs` for it instead of retrying.
