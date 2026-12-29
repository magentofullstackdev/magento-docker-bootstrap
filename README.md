<h1 align="center">Magento / MageOS Docker Bootstrap</h1>

<p align="center">
  <a href="https://github.com/magentofullstackdev/magento-docker-bootstrap/actions/workflows/smoke.yml"><img src="https://img.shields.io/github/actions/workflow/status/magentofullstackdev/magento-docker-bootstrap/smoke.yml?branch=main&style=flat-square&label=Smoke%20test" alt="Smoke test"></a>
  <a href="https://github.com/magentofullstackdev/magento-docker-bootstrap/releases"><img src="https://img.shields.io/github/v/release/magentofullstackdev/magento-docker-bootstrap?style=flat-square&label=Release" alt="Latest release"></a>
  <a href="./LICENSE"><img src="https://img.shields.io/github/license/magentofullstackdev/magento-docker-bootstrap?style=flat-square&color=eab308" alt="MIT License"></a>
  <a href="#prerequisites"><img src="https://img.shields.io/badge/Docker-Compose%20v2-2496ED?style=flat-square" alt="Docker with Compose v2"></a>
  <a href="#how-container-ips-work"><img src="https://img.shields.io/badge/Runs%20on-Linux%20%7C%20macOS%20%7C%20Windows-0d9488?style=flat-square" alt="Runs on Linux, macOS and Windows"></a>
</p>
<p align="center">
  <a href="#compatibility-matrix"><img src="https://img.shields.io/badge/PHP-8.1%20%7C%208.2%20%7C%208.3%20%7C%208.4%20%7C%208.5-777BB4?style=flat-square" alt="PHP 8.1 to 8.5"></a>
  <a href="#compatibility-matrix"><img src="https://img.shields.io/badge/Magento-2.4.6%20%7C%202.4.7%20%7C%202.4.8%20%7C%202.4.9-F46F25?style=flat-square" alt="Magento 2.4.6 to 2.4.9"></a>
  <a href="#compatibility-matrix"><img src="https://img.shields.io/badge/Mage--OS-2.x%20%7C%203.x%20%7C%204.x-EA580C?style=flat-square" alt="Mage-OS 2.x, 3.x and 4.x"></a>
</p>

<p align="center">A configurable, batteries-included Docker dev environment for Magento 2 (Open Source / Adobe Commerce / Cloud) and MageOS, built around the daily ergonomics of a working Magento developer.</p>

## Why this exists

I've been running Magento 2 stores for years and, over time, my local Docker setup grew into something I genuinely enjoy using every day. xdebug just works. `n98-magerun2`, `flushfront`, `dbimport`, `magento` aliases — all there from the moment a container boots. Bash history persists. Clearing Redis is one command. Switching projects doesn't mean fighting subnet conflicts. None of it is magic — it's just an accumulation of small choices that add up to "I never have to think about my dev environment, I just work."

A few colleagues started borrowing my Docker setup and kept telling me it was noticeably faster and easier than the alternatives they'd tried. At some point it felt selfish to keep it private, so here it is — cleaned up, made configurable, and tested across macOS and Linux.

If you want a Magento dev stack you can spin up in five minutes, that gets out of your way for the rest of the day, this is for you. Take it, use it, fork it, send PRs.

## Supported flavors

This stack runs **any flavor of Magento 2 that shares the same codebase**: Magento Open Source, Adobe Commerce on-premise, Adobe Commerce Cloud, and MageOS. Behind the scenes, it's all the same PHP application with different module sets layered on top.

A few practical notes:

- **Magento Open Source / MageOS**: works out of the box, no credentials required (use the MageOS repository for the credential-free path). MageOS publishes its own compatibility matrix at [mage-os.org/get-started/system-requirements/](https://mage-os.org/get-started/system-requirements/); the entries under `MAGEOS_VERSIONS` in `dockerimages/bin/init.sh` track it (MageOS 4.x and 3.x ≡ Magento 2.4.9, with 4.2.0 the current release and the only patched one; 2.3.0 ≡ 2.4.8-p5 and is the final 2.x; 2.2.x ≡ 2.4.8-p4; 2.0 / 2.1 ≡ 2.4.8-p3).
- **Adobe Commerce on-premise** — works the same, you just need your Marketplace access keys when running `composer create-project` from `repo.magento.com`.
- **Adobe Commerce Cloud** — the application code runs identically. What this stack does **not** do is simulate the Cloud-specific deployment lifecycle (`ece-tools`, `magento-cloud-patches`, post-deploy hooks). For day-to-day development on Cloud projects — writing modules, running tests, debugging — this stack is fine. For testing actual Cloud deployments, use Adobe's official `magento-cloud-docker`.

The compatibility matrix in `dockerimages/bin/init.sh` enforces the right combinations of PHP / database / OpenSearch for each Magento patch release; you can't accidentally pick something Adobe doesn't support.

## What you get

- **PHP-FPM** with Composer 2 (the latest 2.x at build time, so security releases are picked up), n98-magerun2, Xdebug 3 (off until `make xdebug-on`, then zero-config), outgoing mail handed to Mailpit (works with both PHP `mail()` on Magento <= 2.4.7 and Symfony Mailer on 2.4.8+ / MageOS), ImageMagick, full Magento aliases (`magento`, `n98`, `flushfront`, `dbimport`, …) and a seeded `.bash_history` so the shell remembers what you usually do.
- **Nginx** with HTTPS for your local domain (browser-trusted with `make cert`, self-signed otherwise), automatic switching between “direct” and “Varnish-fronted” vhosts.
- **MariaDB or MySQL** — your choice, with version compatibility matched to the Magento release you picked.
- **OpenSearch** — image automatically matched to the Magento version.
- **Valkey or Redis**, **Mailpit** (catches every mail the store sends), **phpMyAdmin**: always on.
- **Varnish 8** (7.7 on MageOS): optional, with a Magento 2 VCL. `make install` connects Magento to it (page cache application and purge host).
- **Node.js 22** — optional, Vite HMR port exposed.
- **RabbitMQ 4.3**: optional (`USE_RABBITMQ=yes`), wired into `make install`.
- **Restore points**: `make snapshot` / `make snapshot-restore`, plus an automatic snapshot before every command that destroys the database.

The stack is designed so the things you do ten times a day take one keystroke and the things you do once never trip you up.

### What's intentionally missing

- **Elasticsearch** — superseded by OpenSearch in Magento 2.4.6+. The stack ships OpenSearch only.

## Prerequisites

- Docker Engine 24+ with the Compose v2 plugin (`docker compose …`).
- GNU Make.
- About 6 GB RAM available to Docker on macOS / Windows.
- Optional: [mkcert](https://github.com/FiloSottile/mkcert) on the host for HTTPS without a browser warning (`make cert`).

## The 5-minute setup

A new store, in one command:

```bash
git clone https://github.com/magentofullstackdev/magento-docker-bootstrap.git myproject
cd myproject
make new            # configure, build and start, download the release, install it
make sethostip      # write the container IP into /etc/hosts (sudo)
```

`make new` asks what `make configure` asks and then runs on its own. With a preset it asks nothing: `make new PRESET=mageos-latest PROJECT_NAME=myshop`. Add `SAMPLE_DATA=yes` for the sample catalog, and `REPO=https://mirror.mage-os.org/` for Magento Open Source without Marketplace keys. It only starts in a checkout whose `httpdocs/` is empty.

The same in single steps, which is also where you start when you bring your own code:

```bash
make configure      # pick Quick (preset) or Custom (8 questions)
make init           # build with --no-cache and start (first run)
make sethostip      # write the container IP into /etc/hosts (sudo)
make create-project # download the release you picked into httpdocs/
make install        # setup:install against the stack's services
```

The last two lines are for a new store; with an existing project see [Bringing your code in](#bringing-your-code-in).

`make configure` opens with a two-choice menu:

- **Quick** — pick one of the curated stack presets (`make presets` to see the list) and the wizard asks only for a project name + whether you want Node.js. From inside the preset menu you can still bail out to the full wizard by picking *Custom*, so you never have to abort and restart.
- **Custom** — the original eight-question flow if no preset matches your target stack.

Want to skip the menu entirely? `make configure PRESET=magento-latest` jumps straight into the preset path, and `make configure PRESET=magento-latest PROJECT_NAME=myshop` skips every prompt.

Open `https://<your-domain>`. The certificate is self-signed, so the browser asks once; `make cert` replaces it with one your browsers trust (see [HTTPS certificate](#https-certificate)).

The admin is at `/admin`, with the user and password of `.env` (`ADMIN_USER` / `ADMIN_PASSWORD`, by default `admin` / `admin123`; to change them, edit `.env` and run `make up` before `make install`). On a stock Magento `make install` switches the admin two-factor login off. On Mage-OS it stays on: the first login sends a set-up mail, which lands in [Mailpit](#service-urls), and the last lines of `make install` print the command that switches it off (from Mage-OS 4.x the passkey login of customer accounts goes off with it, which is why the choice is yours).

For all subsequent starts use `make up` (or `make start` if images are already built). `make init` is reserved for the first build because it forces `--no-cache`.

## Bringing your code in

Once the stack is configured, you have three ways to get a Magento codebase into `httpdocs/`:

| Goal | Command | Prerequisite |
|---|---|---|
| Fresh Magento / MageOS install | `make create-project`, then `make install` (`make new` does both, and the steps before them) | `httpdocs/` is empty |
| Existing project, no DB | `make composer-install` | code already in `httpdocs/`, no DB needed |
| Existing project + DB dump | `make import-db [FILE=path]` | a `.sql.gz` dump in `db_dumps/` |

> **Important**: Magento's project root (the folder with `composer.json`, `bin/`, `app/`, `pub/`) must sit **directly inside `httpdocs/`**, not in a subfolder.

For step-by-step walkthroughs of the three common scenarios — fresh Magento install, fresh MageOS install, or cloning an existing project from Git — see **[docs/INSTALL.md](docs/INSTALL.md)**.

## Command reference

Run `make help` to see the same list grouped and coloured.

### Setup

| Command | What it does |
|---|---|
| `make new` | A new store in one go: `configure` (unless `.env` exists), `up`, `create-project`, `install`. Options: `PRESET=`, `PROJECT_NAME=`, `DOMAIN=`, `REPO=`, `SAMPLE_DATA=yes`. Refuses an `httpdocs/` that is not empty. |
| `make configure` | Interactive bootstrap — opens with a Quick / Custom menu, then writes `.env` and renders `compose.yaml`. |
| `make configure PRESET=<name>` | Skip the menu — load a shipped preset and ask only project name + Node. Optionally also `PROJECT_NAME=…`, `DOMAIN=…`, `USE_NODE=yes\|no` to make it fully non-interactive. |
| `make configure FILE=path/to/answers.env` | Fully non-interactive — reads every answer from a file. CI/scripted setups. See [tests/fixtures/](tests/fixtures/) for examples. |
| `make presets` | List the stack presets shipped under `dockerimages/templates/`. |
| `make rebuild-config` | Re-render `compose.yaml` from current `.env` without re-asking questions. |
| `make check` | Verify `.env` and `compose.yaml` exist. |
| `make ensure-volumes` | Create the external `magento-composer-cache` volume (idempotent). Auto-called by `init` / `up` / `start` / `rebuild`. |
| `make cert` | Browser-trusted HTTPS for the local domain. Needs [mkcert](https://github.com/FiloSottile/mkcert) on the host. |
| `make test` | Run fast smoke tests (no docker run). Refuses to run in a configured checkout: it deletes `.env` and `compose.yaml`. |
| `make test-full` | Run full smoke tests (builds images, brings stack up). Same restriction. |
| `make test-e2e` | Install a real store in a throwaway copy and exercise it (10-20 minutes). Safe in a configured checkout. Options: `PRESET=`, `REPO=`, `KEEP=1`. |

### Container lifecycle (parity with the original `project` script)

| Command | What it does |
|---|---|
| `make init` | `build --no-cache` + `up -d`. Use this on the first run. |
| `make up` | Start (build if needed) and wait until the services are ready. Day-to-day power-on. |
| `make start` | Start already-built containers (no build step) and wait until they are ready. |
| `make update` | Pull newer images, rebuild on current base images, recreate the containers that changed. Keeps the database. |
| `make stop` | Stop containers, keep data. |
| `make restart` | Restart all containers. |
| `make kill` | Stop and remove containers **and volumes**. Destroys the DB, after saving it as an automatic [snapshot](#database-snapshots). |
| `make rebuild` | `kill` + `build --no-cache` + `up`. Full reset. Destroys the DB, after the same automatic snapshot. |
| `make logs` | Tail all logs. |
| `make magento-logs` | Follow Magento's own logs: `var/log/system.log` and `exception.log`. |
| `make ps` | Container status. |

### Shells

| Command | What it does |
|---|---|
| `make shell` | bash inside `php-fpm` as `www-data` (default user). |
| `make shell-root` | bash inside `php-fpm` as root — for fast `apt install` etc. |
| `make redis` | bash inside the redis container. |
| `make db` | bash inside the database container. |

### Networking helpers

| Command | What it does |
|---|---|
| `make myip` | Print the nginx container's IP. |
| `make sethostip` | Write the project's domains (`SITE_HOST` and those of `EXTRA_DOMAINS`) into `/etc/hosts` (sudo): at the web container's IP where no port is published (`PUBLISH_PORTS=no`), at `127.0.0.1` otherwise. Re-runs replace the existing lines. |
| `make setdomain DOMAIN=foo.local` | Update `SITE_HOST` in `.env` and re-render `compose.yaml`. Apply with `make up`: no image is rebuilt, the database is kept, the certificate follows the new name. |
| `make subnets` | List Docker networks with their subnets — handy when debugging subnet conflicts. |
| `make router` | With `PUBLISH_PORTS=proxy`: is the shared router running, and which projects are behind it. See [Several projects at once](#several-projects-at-once). |
| `make router-down` | Remove the shared router and free ports 80 and 443. Refused while a project runs behind it; the next `make up` of such a project starts it again. |
| `make open` | Open the store in your browser. `P=/admin` opens another page. |

### Magento workflows

| Command | What it does |
|---|---|
| `make create-project` | Download a new Magento / MageOS project into `httpdocs/`: repository, package and version come from `.env`. Options: `REPO=`, `PACKAGE=`, `VERSION=`. |
| `make install` | Fresh `bin/magento setup:install` using `.env` values. Idempotent — uses a flag file. |
| `make sample-data` | Add Magento's sample catalog (about 2,000 products, categories, CMS pages) to an installed development store. Takes 5-10 minutes. |
| `make import-db` | Import `db_dumps/latest_dbdump.sql.gz`, run `setup:upgrade`, flush caches. |
| `make composer-install` | `composer install` inside php-fpm. |

### Database snapshots

| Command | What it does |
|---|---|
| `make snapshot [NAME=before-upgrade]` | Save the database to `db_dumps/snapshots/`. |
| `make snapshots` | List the snapshots, manual and automatic. |
| `make snapshot-restore NAME=<name\|latest>` | Replace the database with a snapshot (`latest` is the newest manual one), then flush the Magento cache. |

### Day-to-day

| Command | What it does |
|---|---|
| `make cache-flush` | `bin/magento cache:flush` |
| `make reindex` | `bin/magento indexer:reindex` |
| `make compile` | `setup:upgrade` + `setup:di:compile` |
| `make static-deploy` | `setup:static-content:deploy -f` |
| `make purge` | Delete what Magento rebuilds by itself: `generated/code`, `generated/metadata`, `var/cache`, `var/page_cache`, `var/view_preprocessed`, the content of `pub/static`, then flush the caches. Refuses a store in production mode. |
| `make db-export` | Dump DB into `db_dumps/dump-YYYYMMDD-HHMM.sql.gz` |
| `make db-cli` | MySQL/MariaDB CLI inside the db container |
| `make redis-flush` | `FLUSHALL` |
| `make clean-all` | `kill` (with its automatic snapshot) + remove `.env`, `compose.yaml`, install flag |

### Debugging

| Command | What it does |
|---|---|
| `make doctor` | Check that the project is ready to use. One line per check; a failed one comes with the command that repairs it. See [When something is off](#when-something-is-off-make-doctor). |
| `make xdebug-on` | Load Xdebug: sets `XDEBUG=on` in `.env` and recreates `php-fpm` (a few seconds, nothing else is touched). |
| `make xdebug-off` | Unload it again (`XDEBUG=off`, the default): no engine overhead at all. |
| `make xdebug-status` | Print `Xdebug: ON` / `Xdebug: OFF` based on the running container. |

The state is the `XDEBUG` key in `.env`, applied each time `php-fpm` starts, so it survives `make up`, `make rebuild` and a reboot.

## When something is off: make doctor

`make doctor` goes through what has to be true for the store to work and prints one line per check. A line that starts with `✗` is followed by the command that repairs it:

```
✓ configuration    .env and compose.yaml agree
✓ containers       8 services running and healthy
✓ debug-host       php-fpm resolves host.docker.internal
✓ file-owner       www-data in the container carries your ids (1000:1000)
✓ magento          mage-os community 4.2.0, developer mode
✓ database         schema and data match the code
✓ indexers         all valid
✗ base-url         addresses of another place: default:secure/base_url=https://www.example.com/  (the store redirects there)
      -> bin/magento config:set web/unsecure/base_url https://myshop.local/
      -> bin/magento config:set web/secure/base_url https://myshop.local/
      -> make cache-flush
✓ search           opensearch at opensearch
✗ hosts-file       myshop.local is not known to this machine: the browser cannot find it
      -> make sethostip      (asks for your sudo password)
...
NOT READY: 2 checks failed.
```

What it looks at: `.env` against `compose.yaml` and against the running containers, container health, file ownership, whether Magento starts and its database matches the code, indexers, addresses saved in the database that belong to another place (base URLs, cookie domain: the usual trouble after importing a dump), the extra domains (the store view or website exists and has that address), the search host, whether the domain resolves, the shared router (with `PUBLISH_PORTS=proxy`), three pages, the certificate, Varnish (settings, and a real purge), mail (PHP `mail()` into Mailpit, and a Magento that would send through a real SMTP server), Xdebug.

It changes no setting and no data. With Varnish the page cache is cleaned once, and one test mail goes through Mailpit and is deleted again. The command fails (non-zero exit code) when a check fails, so it also works in a script. It needs `curl` on your machine for the page checks.

## Database snapshots

A snapshot is a restore point for the database: take one before an upgrade, a risky import or a test run, and go back to it in one command.

```bash
make snapshot NAME=before-upgrade          # db_dumps/snapshots/<timestamp>-before-upgrade.sql.gz
make snapshots                             # what is there
make snapshot-restore NAME=latest          # newest manual snapshot
make snapshot-restore NAME=20261228-101500-before-upgrade
```

- **Automatic snapshots.** `make kill`, `make rebuild` and `make clean-all` remove the database volume. Each of them first saves the database to `db_dumps/snapshots/auto/` and prints the command that brings it back. If the snapshot cannot be written, the command stops and nothing is removed. A restore saves the state it replaces the same way.
- The newest 5 automatic snapshots are kept (`SNAPSHOT_KEEP=10` in `.env` changes that). Manual snapshots are never deleted for you.
- `SNAPSHOT=no` skips the automatic snapshot: `make kill SNAPSHOT=no`, or `SNAPSHOT=no` in `.env` for a project whose data you never want to keep.
- A stopped stack is covered too: the db container is started for the dump. An empty database is skipped.
- Snapshots are plain gzipped SQL dumps, so they survive a `make rebuild` onto a newer database version. Going back to an older version, or from MariaDB to MySQL, can fail on collations the target does not know.

## Keeping the stack current

```bash
make update
```

pulls the current image behind every tag in `compose.yaml` (database, cache, Varnish, Mailpit, phpMyAdmin), rebuilds the local images on their current base images, and recreates only the containers whose image changed. The database volume is untouched. Docker never refreshes a tag it already has by itself, so without this a machine keeps running the patch release it happened to pull months ago. Old image layers stay on disk until `docker image prune`.

## HTTPS certificate

The web container serves `https://<your-domain>` with a certificate it picks at start:

1. `server.crt` + `server.key` in `dockerimages/config/nginx/certs/`, when they cover the domain. `make cert` creates them with [mkcert](https://github.com/FiloSottile/mkcert), a tool that runs a private certificate authority on your machine and registers it with the system and the browsers: no warning, a green padlock. You can also drop in a certificate of your own (company CA).
2. Otherwise a self-signed certificate, created once and kept in the same folder, so the browser exception is accepted once and survives restarts and rebuilds.

```bash
sudo apt install mkcert libnss3-tools     # once per machine (brew install mkcert nss on macOS)
make cert                                 # once per project; asks for your password the first time
```

After that the certificate follows the project: `make up` renews it and re-issues it when you change the domain with `make setdomain` or add one to `EXTRA_DOMAINS`. Nothing in the folder is committed.

## More domains: store views and websites

A Magento with several store views or websites usually gives each one a domain. `EXTRA_DOMAINS` in `.env` lists them, comma separated and without spaces, each as `domain[:code[:store|website]]`:

```bash
EXTRA_DOMAINS=de.shop.local:german,b2b-shop.local:b2b:website
```

Then `make rebuild-config && make up` and `make sethostip`. From there on:

- nginx serves every domain and hands Magento the code of the one that was asked for (`MAGE_RUN_CODE` and `MAGE_RUN_TYPE`), with Varnish in front or without. A domain without a code opens the default store.
- The certificate names them: the self-signed one is created again, and `make cert` (or the next `make up`, where mkcert is set up) issues a new trusted one.
- php-fpm resolves them, `make sethostip` writes them, `make up` prints them and `make doctor` checks them.

Magento's side stays yours: the store view or website has to exist (Stores > All Stores in the admin), and its base URL has to be its domain, otherwise Magento sends the visitor back to the first domain. `make doctor` names what is missing and prints the commands; the whole way is in [docs/INSTALL.md](docs/INSTALL.md#more-domains-multi-store).

## Several projects at once

Two projects cannot both bind port 80 of your machine. On Linux they do not have to: every container has its own IP (see [How container IPs work](#how-container-ips-work)), the domain in `/etc/hosts` points at the web container, and nothing needs a port on the host.

`PUBLISH_PORTS` in `.env` controls this:

| Value | Meaning |
|---|---|
| `no` | No host ports. Services answer on their container IPs (`make up` prints them). Several projects run side by side, and nothing is reachable from your LAN. Linux only. |
| `yes` | The classic ports on `localhost` (80, 443, 3300, 8025, 8080, ...). One such project at a time. |
| `proxy` | Several projects at once where container IPs cannot be reached: macOS, Windows, WSL. One small router takes ports 80 and 443 for all of them. Experimental, see below. |

`make configure` writes `no` on Linux with a native Docker engine and `yes` everywhere else (macOS, Windows, WSL, Docker Desktop and rootless Docker cannot reach container IPs from the host). A `.env` from before this setting has no such key and keeps publishing, so existing projects behave as they always did. To switch a project: set the key, then `make rebuild-config && make up`.

With `no`, tools that pointed at `localhost` need the new address once: the database client goes to `10.10.X.2:3306`, a Vite setup that hard-codes `localhost:5173` to `10.10.X.7:5173`.

### macOS, Windows, WSL: the shared router (experimental)

`PUBLISH_PORTS=proxy` is never chosen for you. What it does:

- One nginx container per machine, `magento-router`, listens on `127.0.0.1:80` and `127.0.0.1:443`. `make up` starts it when it is missing; it belongs to no project and holds no configuration of any.
- A project in this mode publishes neither port. Its web container joins the router's network under its domains (`SITE_HOST` and `EXTRA_DOMAINS`), and the router passes each connection to the container that carries the requested name. HTTPS goes through untouched, so every project keeps its own certificate, self-signed or from `make cert`.
- The other services get ports of the project's own on `localhost`, counted from `20000 + DOCKER_SUBNET_BASE * 10`: database `+0`, phpMyAdmin `+1`, Mailpit `+2` (SMTP `+3`), Varnish `+4`, RabbitMQ UI `+5` (AMQP `+6`), Vite `+7`. With `DOCKER_SUBNET_BASE=5` Mailpit is `http://localhost:20052`. `make up` prints them.

To switch a project:

```bash
# .env
PUBLISH_PORTS=proxy
DOCKER_SUBNET_BASE=10        # macOS / Windows only: a number of its own per project (5, 10, 15, ...)
```

```bash
make rebuild-config && make up
make sethostip                # the domains now point at 127.0.0.1
```

On macOS and Windows every project was given the same `DOCKER_SUBNET_BASE` (it is not used for a subnet there), and in this mode the number decides the host ports: `make up` stops and names a free one when two projects share it. A project configured with the mode already set (`PUBLISH_PORTS=proxy make configure`, `PUBLISH_PORTS=proxy make new ...`) gets a free number by itself.

Things to know:

- A domain belongs to one running project. `make up` refuses a second project with a domain that is already behind the router.
- A project with `PUBLISH_PORTS=yes` and the router want the same two ports: stop the one or switch it too.
- `make router` shows the router and who is behind it. It keeps running when the last project stops; `make router-down` removes it and frees the ports.
- Docker Desktop for Mac 4.97 and later binds ports 80 and 443 on `127.0.0.1` by itself. Version 4.88 and earlier needs "Allow privileged port mapping" switched on (Settings > Advanced), or the router cannot start.
- A Vite setup has to tell the browser the new port: `server.hmr.clientPort` (`20000 + DOCKER_SUBNET_BASE * 10 + 7`).
- Start such a project with `make up` or `make start`, not with a bare `docker compose up`: the make targets create the router and its network first. Without them Compose stops with "network magento-router declared as external, but could not be found".
- WSL: the browser runs on Windows and reads the Windows hosts file (`C:\Windows\System32\drivers\etc\hosts`), so the line `127.0.0.1 <domain>` goes there; `make sethostip` writes the one inside WSL.
- Linux does not need it (`no` is simpler and has no router), but it works there too.
- The extra hop costs next to nothing. On a Mage-OS 4.2.0 test store on Linux the same uncached page took 70 ms straight from the web container and 70 ms through the router; a page served by Varnish took 3 ms and 3 to 4 ms.

It is marked experimental because it has been tested on Linux only, with two stores at once behind one router. If you run it on a Mac or on Windows, an issue saying how it went is welcome.

### macOS: speed

Most of the time a page takes on macOS goes into file access across the boundary between macOS and Docker's Linux machine. What helps, from cheap to costly:

- Docker Desktop: keep VirtioFS, the default, as the file sharing implementation (Settings > General, "Choose file sharing implementation for your containers"). Its synchronized file shares (Pro, Team and Business subscriptions) keep a copy of `httpdocs/` inside the Linux machine and are made for projects of this size, 100,000 files and more.
- [OrbStack](https://orbstack.dev) is an alternative to Docker Desktop that runs the same `docker compose` files and is known for fast file sharing. Nothing in this stack depends on which of the two you use.
- PHP checks on every request whether a file changed (`opcache.revalidate_freq = 0` in `dockerimages/config/php-fpm/config/php-fpm.ini`). Raising it to `2` makes PHP look at most every two seconds, at the price of an edit that takes that long to show. The file is mounted, so `docker compose restart php-fpm` applies it. Worth a try; not measured on a Mac yet.
- Xdebug stays off until you need it (`make xdebug-on`): see [Xdebug](#xdebug).

## Commands from the host

`make shell` is still the way in for longer sessions. For one command, the wrappers in `bin/` run it inside the php-fpm container as `www-data`:

```bash
bin/magento cache:flush
bin/composer require vendor/module
bin/n98 sys:info
```

They work from any folder. Inside `httpdocs/` the command runs in the matching folder of the container, so `bin/composer` in `httpdocs/app/code/Vendor/Module` acts on that module. Output can be piped (`bin/magento config:show | grep base_url`).

## Your own make targets

Targets that only make sense for you or for one project go in `Makefile.local` next to the Makefile. It is loaded when present and ignored by git:

```make
deploy-dev:  ## setup:upgrade + compile + static content
	@$(PHP_EXEC) bash -c 'cd /var/www/html && bin/magento setup:upgrade && bin/magento setup:di:compile && bin/magento setup:static-content:deploy -f'
```

Everything the Makefile defines is available (`$(DC)`, `$(PHP_EXEC)`, the `.env` values), and a target with a `## description` shows up in `make help`.

## Your own changes to the stack

`compose.yaml` is generated and overwritten by `make rebuild-config`. For something of your own (one more service, a port, an environment variable, a mount) create `compose.override.yaml` next to it. Docker Compose merges the two on every command, `make rebuild-config` never touches it, and git ignores it:

```yaml
# compose.override.yaml
services:
  php-fpm:
    environment:
      MY_FEATURE_FLAG: "1"
  db:
    ports:
      - "3307:3306"
```

`make up` applies it.

## RabbitMQ

Off by default: Magento Open Source and MageOS run their queues on the database without it. To add it, set `USE_RABBITMQ=yes` (`make configure PRESET=... USE_RABBITMQ=yes`, or edit `.env` and run `make rebuild-config && make up`).

- `make install` on a stack with RabbitMQ configures Magento for it.
- An installed project needs it once by hand:

  ```bash
  bin/magento setup:config:set --amqp-host=rabbitmq --amqp-port=5672 --amqp-user=magento --amqp-password=magento --amqp-virtualhost=/
  bin/magento setup:upgrade
  ```
- Management UI: see [Service URLs](#service-urls), login `magento` / `magento`. The version is `RABBITMQ_VERSION` in `.env` (4.3, what Adobe lists for the current patch of every supported release line).

## How container IPs work

This was the macOS pain point in my original setup. The initializer detects your OS and behaves differently:

**On Linux**, each service gets a fixed IP in a `10.10.X.0/24` subnet. The third octet is auto-detected at `make configure` time: the bootstrap scans existing Docker networks and host routes, picks the first free `/24` from the candidate list `10.10.{5, 10, 15, …, 250}` (step 5, 50 slots), and writes the chosen value into `.env` as `DOCKER_SUBNET_BASE`. Only the third octet varies between projects — the last octet stays the same so muscle memory carries over:

| Service | Last octet | Example (DOCKER_SUBNET_BASE=110) |
|---|---|---|
| db | `.2` | 10.10.110.2 |
| redis | `.3` | 10.10.110.3 |
| web (nginx) | `.4` | 10.10.110.4 |
| php-fpm | `.5` | 10.10.110.5 |
| opensearch | `.6` | 10.10.110.6 |
| nodejs | `.7` | 10.10.110.7 |
| mailpit | `.8` | 10.10.110.8 |
| phpmyadmin | `.9` | 10.10.110.9 |
| varnish | `.10` | 10.10.110.10 |
| rabbitmq | `.11` | 10.10.110.11 |

The php-fpm container's `extra_hosts` automatically points the local domain at the ingress IP (Varnish if enabled, otherwise nginx) so cron / CLI requests resolve correctly. With `PUBLISH_PORTS=no`, `make sethostip` writes the web container's IP into your host's `/etc/hosts`.

If you ever hit a subnet conflict later (a VPN comes up, you spin up another project), edit `DOCKER_SUBNET_BASE` in `.env` and run `make rebuild-config && make rebuild`. Use `make subnets` to see what's already taken.

**On macOS / Windows**, the static-IP block is dropped entirely: Docker Desktop ignores `ipv4_address` on user-defined bridges. Containers find each other via Docker's built-in service-name DNS (`db`, `redis`, `php-fpm`, …), and `extra_hosts` uses `host.docker.internal` + `host-gateway`. `make sethostip` writes `127.0.0.1` there: a container's own IP cannot be reached from the host, the ports published on `localhost` can (or the router, with `PUBLISH_PORTS=proxy`).

So `make sethostip` is the right command on every OS: the address it writes follows `PUBLISH_PORTS`.

## Xdebug

Off by default, because a loaded Xdebug slows every request down whether you debug or not. `make xdebug-on` loads it, on port **9001** (mapped to host). From then on every request and every command-line run looks for your IDE, so there is nothing to trigger: listen in the IDE and it connects.

- **PhpStorm**: enable “Listen for PHP Debug Connections”, set the language level to your chosen PHP version, mark `httpdocs/` as the deployment root, and add a path mapping `httpdocs/` -> `/var/www/html`. The IDE server name configured in the container is `${SITE_NAME}Docker` (your project name, capitalised — e.g. `HyperionDocker`).
- **When you are done**: `make xdebug-off`.

`xdebug.discover_client_host=true` means you do not need to set a client IP: Xdebug talks back to whoever opened the connection. Command-line runs (`bin/magento`, cron) have no such connection and look for the IDE on `host.docker.internal`, which the container resolves to your computer on every platform.

### Why it is off by default

Loaded, Xdebug costs time on every request even with no debug session. On a Mage-OS 4.2.0 test store in developer mode a page took 125 ms with Xdebug loaded and 73 ms without it. So it stays out until you ask for it:

```bash
make xdebug-on        # XDEBUG=on in .env, php-fpm recreated
make xdebug-off       # back to the default
make xdebug-status    # ON / OFF
```

Off means the `zend_extension` is not loaded at all (not just `xdebug.mode=off`), so there is no engine overhead. The `make up` banner shows the current state.

## Service URLs

`make up` prints the addresses that apply to your project. Which column that is depends on `PUBLISH_PORTS` in `.env` (see [Several projects at once](#several-projects-at-once)); `X` is `DOCKER_SUBNET_BASE`, and `P` is `20000 + X * 10` (`20050` for `X = 5`).

| Service | `PUBLISH_PORTS=yes` | `PUBLISH_PORTS=no` (Linux) | `PUBLISH_PORTS=proxy` |
|---|---|---|---|
| Storefront | `https://${SITE_HOST}` | same | same |
| Admin | `https://${SITE_HOST}/admin` | same | same |
| Mailpit (mail UI) | `http://localhost:8025` | `http://10.10.X.8:8025` | `http://localhost:P+2` |
| phpMyAdmin | `http://localhost:8080` | `http://10.10.X.9` | `http://localhost:P+1` |
| Varnish (if enabled) | `http://localhost:8081` | `http://10.10.X.10` | `http://localhost:P+4` |
| RabbitMQ UI (if enabled) | `http://localhost:15672` | `http://10.10.X.11:15672` | `http://localhost:P+5` |
| Vite HMR (if Node enabled) | `http://localhost:5173` | `http://10.10.X.7:5173` | `http://localhost:P+7` |
| MySQL/MariaDB | `localhost:3300` | `10.10.X.2:3306` | `localhost:P` |
| Xdebug | `9001` | | |

## How `make configure` works

The initializer opens with a two-option menu:

- **Quick** — pick a curated stack preset (`make presets` lists them) and the wizard asks only for a project name + whether to enable Node.js. SITE_HOST is derived as `<project>.local`. From inside the preset menu, picking *Custom* falls through into the full wizard, so a misclicked Quick path never forces you to abort.
- **Custom** — the original eight-question wizard:
  1. Project name (used as the Docker network, volume prefix, container prefix).
  2. Local domain (e.g. `myproject.local`).
  3. Platform: Magento 2 (Open Source / Adobe Commerce) vs MageOS.
  4. Version (sorted newest-first).
  5. PHP version (only the versions compatible with the chosen Magento release).
  6. Database engine and version. MySQL is auto-skipped on releases where Adobe dropped it (currently 2.4.6 / 2.4.7 on-prem after the MySQL 8.0 EOS, 30 Apr 2026).
  7. Cache backend (Valkey or Redis). Only asked when the matrix lists both; otherwise auto-picked (e.g. 2.4.9 ships Valkey only).
  8. Whether to enable Varnish.
  9. Whether to enable Node.js.

Both paths write `.env` and render `compose.yaml` through the same code path — the preset path simply composes a synthetic config file on the fly so it goes through the same compatibility-matrix validation as the `FILE=` flow.

### Bypassing the menu

| You want | Run |
|---|---|
| Quick path, ask only project name + Node | `make configure PRESET=magento-latest` |
| Quick path, no prompts at all | `make configure PRESET=magento-latest PROJECT_NAME=myshop USE_NODE=no` |
| Override the derived domain too | `make configure PRESET=magento-latest PROJECT_NAME=myshop DOMAIN=staging.local` |
| Replay the same stack across CI / projects | `make configure FILE=path/to/answers.env` (full env, like the fixtures in `tests/fixtures/`) |

### Shipped presets

Run `make presets` for the live list. Currently:

| Preset | Stack |
|---|---|
| `magento-latest`  | Magento 2.4.9 + PHP 8.5 + MariaDB 12.3 + OpenSearch 3.10 + Valkey 9 + Varnish 8 |
| `magento-current` | Magento 2.4.8 + PHP 8.4 + MariaDB 11.8 + OpenSearch 3.10 + Valkey 8.1 + Varnish 8 |
| `magento-legacy`  | Magento 2.4.6 + PHP 8.2 + MariaDB 10.11 + OpenSearch 2.19 + Redis 7.0 + Varnish 8 |
| `mageos-latest`   | MageOS 4.2.0 (Magento 2.4.9 base) + PHP 8.4 + MariaDB 12.3 + OpenSearch 3.10 + Valkey 8.1 + Varnish 7.7 |
| `mageos-legacy`   | MageOS 2.3.0 (Magento 2.4.8-p5 base) + PHP 8.4 + MariaDB 11.8 + OpenSearch 3.0 + Valkey 8.1 + Varnish 7.7 |

Presets live in `dockerimages/templates/*.env` and ship without `PROJECT_NAME`, `SITE_HOST` or `USE_NODE` — those are per-project and come from the wizard (or env vars). Each one is exercised by `make test` against the compatibility matrix, so a matrix change without a corresponding preset bump fails CI.

### Cache backend (Valkey vs Redis)

Adobe replaced Redis with Valkey across the 2.4.x line starting at
2.4.6-p11 / 2.4.7-p5 / 2.4.8 / 2.4.9 (Redis 7.2 reached EOS and the Redis
license change made the upstream Redis image incompatible with Adobe's
distribution model). The wizard exposes the choice as `CACHE_ENGINE` in
`.env`:

- `CACHE_ENGINE=valkey` (default on every release where Adobe certifies it).
  Image: `valkey/valkey:${VALKEY_VERSION}-alpine`. 2.4.9 forces this -
  Adobe does not certify Redis at all on 2.4.9.
- `CACHE_ENGINE=redis` (legacy). Image: `redis:${REDIS_VERSION}-alpine`.
  Pick this if your codebase pins to a patch level below Valkey adoption
  (e.g. 2.4.6 baseline through 2.4.6-p10).

The Docker service NAME stays `redis` in both cases, so `app/etc/env.php`
keeps pointing at `redis:6379`: Valkey is RESP-protocol-compatible with
Redis, so phpredis (the PECL client baked into the php-fpm image) needs
no changes. Flip `CACHE_ENGINE` in `.env` and run `make rebuild-config &&
make restart` to switch engines without touching anything else.

To regenerate `compose.yaml` after editing `.env` by hand, run `make rebuild-config` (no questions). To start over, `make clean-all`.

## Repository layout

```
.
├── Makefile
├── Makefile.local               # optional: your own make targets (not in git)
├── compose.override.yaml        # optional: your own changes to the stack (not in git)
├── bin/                         # magento, composer, n98: run inside php-fpm from the host
├── compose.yaml                 # generated by `make configure`
├── .env                         # generated by `make configure`
├── httpdocs/                    # your Magento codebase lives here
├── db_dumps/                    # drop your DB dumps here; snapshots/ holds the restore points
└── dockerimages/
    ├── bin/
    │   ├── init.sh              # interactive bootstrap (Quick / Custom + PRESET=)
    │   ├── render-compose.sh    # idempotent compose renderer
    │   ├── snapshot.sh          # database snapshots (make snapshot*)
    │   ├── cert.sh              # mkcert certificate (make cert)
    │   ├── doctor.sh            # the checks behind make doctor
    │   └── router.sh            # the shared router of PUBLISH_PORTS=proxy
    ├── templates/               # stack presets surfaced by `make presets`
    │   ├── magento-latest.env
    │   ├── magento-current.env
    │   ├── magento-legacy.env
    │   └── mageos-latest.env
    └── config/
        ├── database/            # MariaDB / MySQL tuning
        ├── nginx/               # nginx + 2 vhost templates (direct / varnish), certs/ for HTTPS
        ├── nodejs/              # Node 22 image
        ├── router/              # nginx.conf of the shared router (PUBLISH_PORTS=proxy)
        ├── php-fpm/             # parametrized PHP-FPM image (PHP_VERSION ARG)
        │   ├── bin/             # install.sh, create-project.sh, sample-data.sh, user-sudoers
        │   ├── config/          # php-fpm.ini, php-fpm.conf, xdebug.ini
        │   └── users/           # .bashrc, .bash_history (mounted live)
        └── varnish/             # default.vcl
```

## File permissions (host user mapping)

`make configure` records your host user and group ids in `.env` as `HOST_UID` / `HOST_GID`. When the images build, `www-data` (php-fpm), the `nginx` worker user (web) and `node` (nodejs) are remapped to those ids. Everything PHP, nginx or npm writes into `httpdocs/` therefore belongs to you on the host, and everything you edit on the host is writable inside the container, on Linux, macOS and WSL alike. No `chown` juggling, no world-writable directories.

- The ids are captured from the user running `make configure`. Override with `HOST_UID=... HOST_GID=... make configure` (CI, shared machines).
- Fallback to `1000:1000` when configuring as root or on a native Windows host (NTFS bind mounts ignore uids).
- macOS ids such as `501:20` are fine: the images use non-unique ids, so gid 20 colliding with Debian's `dialout` group is harmless (you may see `dialout` as the group name in `ls -l` inside the container; it is still your gid).
- Changing the ids later: edit `.env`, then `make rebuild-config && docker compose build php-fpm web nodejs && make stop && make up`.
- Older `.env` files without these keys keep the historic `1000:1000`. Re-run `make configure` (or add the two lines) to adopt your real ids. If the container previously wrote files as `1000` on a non-1000 host, fix them once on the host: `sudo chown -R $(id -u):$(id -g) httpdocs`.

## The php-fpm image (Composer version, prebuilt base)

The php-fpm image builds in two stages (`dockerimages/config/php-fpm/Dockerfile`):

- **`base`**: PHP, every extension, Composer, n98-magerun2. Nothing in it depends on your machine, and it is the slow part (about 25 extensions get compiled, several minutes). It ends with a self-test that fails the build when a PHP extension Magento requires is missing.
- **`final`**: the helper scripts from your checkout plus the `www-data` remap to your `HOST_UID` / `HOST_GID`. A few seconds.

Three `.env` keys control it:

| Key | Default | Effect |
|---|---|---|
| `COMPOSER_VERSION` | `2` | Tag of the official `composer` image the binary is copied from. `2` follows the latest 2.x, so every rebuild picks up Composer's security releases. Set `2.2` (the LTS line) or an exact version such as `2.11.4` only when a project needs it. |
| `N98_VERSION` | `auto` | n98-magerun2 release. `auto` is the latest phar, except on PHP 8.1 where it is 9.5.1. |
| `PREBUILT_IMAGES` | `no` | `yes` starts the final stage from a published base image instead of building `base` on your machine. |

After changing any of them: `make rebuild-config && make up` (rebuilds what changed, keeps the database).

**Why Composer is not pinned to a minor.** Composer ships security fixes only on its newest minor and on the 2.2 LTS line. The earlier pin (`composer:2.10`) froze at 2.10.3 in August 2026 and missed the fixes in 2.11.0, 2.11.2, 2.11.3 and 2.11.4: code execution through a crafted `composer.lock` or a prepared project directory, archives writing outside the package directory, repository credentials sent to the wrong host. Adobe's table still lists 2.10; MageOS runs its CI on the current 2.11.x for Magento 2.4.7 and later.

**How updates reach you.** The generated `compose.yaml` sets `pull: true` on the php-fpm build, so every `make up` / `make build` checks the registry for the tags the image is built from and rebuilds only what moved: a few seconds when a new Composer is out, the whole `base` stage when the PHP image itself was republished (or a download, with prebuilt images). Without that setting Docker prefers a tag that already sits in the local image store, however old: a `composer:2` pulled months ago for something else would silently end up in the image. Two consequences:

- Offline, `make up` cannot check the registry and stops. Use `make start`, which starts the existing containers without building.
- A project configured before 1.5.1 has neither `pull: true` nor `COMPOSER_VERSION` in its generated files. Run `make rebuild-config && make up` once.

**Prebuilt base images.** With `PREBUILT_IMAGES=yes`, the build pulls `<repository>:<PHP_VERSION>` and only runs the final stage, so a new project is ready in seconds and all your projects share the same base layers on disk instead of a separate ~1 GB image each. The images are rebuilt every week by `.github/workflows/publish-images.yml` for amd64 and arm64, with an SBOM and signed provenance. That weekly rebuild is also how PHP patch releases and Composer fixes reach an existing project: the next `make up` pulls the new base and redoes the final stage. Two details:

- A pinned `COMPOSER_VERSION` or `N98_VERSION` falls back to a local build on its own, because the published image carries the defaults.
- `PREBUILT_PHP_IMAGE=<repository>` in `.env` selects the repository (your own registry, a fork). The bootstrap's own repository is not published yet: until it is, `PREBUILT_IMAGES=yes` needs this key, and the default stays `no`.

nginx and Node.js always build locally: they take seconds and carry host-specific data (your user ids).

## Compatibility matrix

The initializer enforces these combinations (extend the maps at the top of `dockerimages/bin/init.sh` to add more):

| Release | PHP (recommended) | DB | OpenSearch | Cache | Varnish |
|---|---|---|---|---|---|
| Magento 2.4.6 (p15) | 8.1, 8.2 (8.2) | MariaDB 10.11 | 2.19, 3.0, 3.10 | Valkey 8.1, Redis 7.0 (legacy) | 8 |
| Magento 2.4.7 (p10) | 8.2, 8.3 (8.3) | MariaDB 10.11/11.8 | 2.19, 3.0, 3.10 | Valkey 8.1, Redis 7.2 (legacy) | 8 |
| Magento 2.4.8 (p5) | 8.3, 8.4 (8.4) | MariaDB 11.4/11.8, MySQL 8.4 | 2.19, 3.0, 3.10 | Valkey 8.1, Redis 7.4 (legacy) | 8 |
| Magento 2.4.9 | 8.4, 8.5 (8.5) | MariaDB 11.8/12.3, MySQL 8.4 | 3.0, 3.10 | Valkey 9 | 8 |
| MageOS 4.0.0 to 4.2.0 (≡ Magento 2.4.9, 4.2.0 is the current release) | 8.3, 8.4, 8.5 (8.4) | MariaDB 11.4/11.8/12.3, MySQL 8.4 | 2.19, 3.0, 3.10 | Valkey 8.1, Redis 8.2 | 7.7 |
| MageOS 3.0.0 to 3.6.0 (≡ Magento 2.4.9, EOL since 4.0.0) | 8.3, 8.4, 8.5 (8.4) | MariaDB 11.4/11.8/12.3, MySQL 8.4 | 2.19, 3.0, 3.10 | Valkey 8.1, Redis 8.2 | 7.7 |
| MageOS 2.3.0 (≡ Magento 2.4.8-p5) | 8.3, 8.4 (8.4) | MariaDB 10.6/10.11/11.4/11.8, MySQL 8.4 | 2.19, 3.0 | Valkey 8.1, Redis 7.4 | 7.7 |
| MageOS 2.2.x (≡ Magento 2.4.8-p4) | 8.3, 8.4 (8.4) | MariaDB 10.6/10.11/11.4/11.8, MySQL 8.4 | 2.19, 3.0 | Valkey 8.1, Redis 7.4 | 7.7 |
| MageOS 2.0 / 2.1 (≡ Magento 2.4.8-p3) | 8.3, 8.4 (8.4) | MariaDB 10.6/10.11/11.4, MySQL 8.4 | 2.19 | Valkey 8.0, Redis 7.4 | 7.6 |

Each Magento row tracks the current patch level of that release as listed on Adobe's on-prem system-requirements page (checked December 2026). Adobe no longer publishes a new `-pN` composer release between the annual May drop; security fixes arrive as monthly isolated patch zips, so the matrix keys stay the same and only the rows move. MageOS 3.x is the Magento 2.4.9 rebuild and 4.x is a MageOS-only feature major on that same base with no infrastructure changes, so both lines share one spec; MageOS patches only its latest release, so 2.x, 3.x, 4.0.0 and 4.1.0 are kept purely for projects pinned to them. MageOS 4.2.0 is also the only release here that Composer installs without an advisory override (see [docs/INSTALL.md](docs/INSTALL.md#composer-refuses-to-install-security-advisories)).

Cache and Varnish image tags are auto-selected by the configurator from this matrix: you don't get a prompt for them, because picking a mismatched version against a given Magento patch is the kind of subtle breakage we want to make impossible. The selected tags land in `.env` as `REDIS_VERSION` / `VALKEY_VERSION` / `VARNISH_VERSION`; override there if your project deliberately runs a different version. OpenSearch is listed by Adobe as a major version only, so each row offers the first 3.x tag and the current latest minor (3.10.1); pick the latest for new projects.

> **2.4.9 dropped a lot of legacy versions.** PHP 8.5 is the only certified runtime (8.4 is upgrade-only, 8.2 / 8.3 are gone), MySQL 8.0 and MariaDB 10.x / 11.4 are out, Redis is not certified at all (Valkey 9 only), and OpenSearch 3.x is the only supported search engine.

> **2.4.6 is in extended support** (regular support ended 11 Aug 2026). It stays in the matrix for projects that cannot move yet. The `php:8.1` Docker image is frozen at 8.1.34 and receives no security fixes; prefer PHP 8.2 on 2.4.6. The php-fpm image automatically pins n98-magerun2 9.5.1 on PHP 8.1 because n98 10.x needs PHP 8.2+ (override with `N98_VERSION` in `.env`).

Always confirm against the Adobe system-requirements page for the exact patch release before going live with these picks. OpenSearch images come from the official `opensearchproject/opensearch` registry on Docker Hub (not Adobe's `magento-cloud-docker-opensearch`, which has historically been irregular about publishing tags for newer OpenSearch releases). The required Magento plugins (`analysis-icu`, `analysis-phonetic`) are baked in by a thin build layer in `dockerimages/config/opensearch/Dockerfile` on top of the official image (the official image has no env hook for plugin installation), so the first `make up` / `make rebuild` builds a local `<project>-opensearch:<version>` image.

To see what OpenSearch versions are currently available on Docker Hub before extending the matrix, run `make check-images`. `make check-matrix` compares the matrix with the releases Magento and MageOS publish (a release the matrix does not know, a PHP version a release does not accept); a weekly CI job runs it.

## Contributing

Pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). The most useful contributions are usually new entries in the compatibility matrix as Magento patch releases land, and any sharp-edge fixes you hit on a host OS I haven't tested on.

## License

[MIT](LICENSE) — do whatever you want with it, just don't blame me if your laptop catches fire.

---

**Author**: Sergiu Ro. · [ropot.dev](https://ropot.dev) · `sergiu@ropot.dev`

If this saves you a few hours of yak-shaving, drop me a line. Always happy to hear how other people use it.
