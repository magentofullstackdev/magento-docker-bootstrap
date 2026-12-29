# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.6.0] - 2026-12-29

Faster by default, a store in one command, a check that says what is wrong and how to repair it, more domains for one Magento, and several projects at once on macOS and Windows (experimental).

### Added

- **`make new`: from an empty checkout to a store that answers, in one command.** It runs `configure` (unless a `.env` is there), `up`, `create-project` and `install`, and ends with the one step that needs your password, `make sethostip`. `make new PRESET=mageos-latest PROJECT_NAME=myshop` asks nothing; `REPO=`, `PACKAGE=` and `VERSION=` are handed on to the download. It refuses to start when `httpdocs/` holds anything, and refuses a `PRESET=` over an existing configuration instead of ignoring it. On the test machine a Mage-OS 4.2.0 store with sample data was ready in about 3 minutes with a warm Composer cache.
- **`make sample-data`, and `SAMPLE_DATA=yes` on `make new`.** Adds Magento's sample catalog (2,046 products, categories, CMS pages) to an installed development store. Beyond `sampledata:deploy` and `setup:upgrade` it moves the files of the downloadable products to where the installer looks for them (the media package puts them one folder too deep and those six products are otherwise skipped), synchronises the media gallery, and, with code from `repo.magento.com`, lends the Marketplace keys of the container's Composer home to the download and removes them again.
- `make test-e2e NEW=1` runs the end-to-end test through `make new`, and `SAMPLE_DATA=yes` adds the sample catalog and checks it.
- **`make doctor`: is the project ready to use, and if not, what repairs it.** One line per check, and every failed one is followed by its command. It compares `.env` with `compose.yaml` and with the running containers, then looks at container health, file ownership, whether Magento starts and its database matches the code, indexers, the domain in `/etc/hosts`, three pages, the certificate, Varnish (settings and a real purge), mail and Xdebug. After a database import it finds what the dump brought along: base URLs and a cookie domain of another place, a search host that is not this stack's, a Magento that would send mail through a real SMTP server. It changes no setting and no data, needs nothing but Docker and `curl`, and fails with a non-zero exit code when a check does.
- `make purge` deletes what Magento rebuilds by itself (`generated/code`, `generated/metadata`, `var/cache`, `var/page_cache`, `var/view_preprocessed`, the content of `pub/static`) and flushes the caches. It refuses a store in production mode.
- `make magento-logs` follows `var/log/system.log` and `exception.log`; `make open` opens the store in your browser (`P=/admin` for another page).
- `compose.override.yaml` is now the documented place for your own changes to the stack (a service, a port, an environment variable): Docker Compose merges it, `make rebuild-config` leaves it alone, git ignores it.
- `make check-matrix` compares the compatibility matrix with the releases Magento and MageOS publish, and a weekly CI job runs it: a new release or a PHP version a release does not accept turns the job red.
- **Several projects at once on macOS, Windows and WSL: `PUBLISH_PORTS=proxy` (experimental).** Where the host cannot reach container IPs, two projects fought over ports 80 and 443. In this mode neither takes them: one small nginx container per machine, the router, listens on `127.0.0.1:80` and `:443` and passes each connection to the project the requested domain belongs to. HTTPS goes through untouched (by the name in the TLS handshake), so every project keeps its own certificate, and the router holds no configuration of any project: a project registers by joining the router's network under its domains. The other services get ports of the project's own on `localhost`, counted from `20000 + DOCKER_SUBNET_BASE * 10` (`make up` prints them). `make up` starts the router when it is missing and refuses a project whose domain or port numbers another one already has; `make router` shows it, `make router-down` removes it; `make doctor` has a `router` check. Never a default: set the key in `.env`, then `make rebuild-config && make up` and `make sethostip`. Tested on Linux with two stores behind one router, not yet on a Mac: see [Several projects at once](README.md#several-projects-at-once).
- **More domains for one Magento: `EXTRA_DOMAINS`.** A store view or a website on a domain of its own took edits to the nginx vhost, the certificate and the hosts file. Now it is one key in `.env`, `EXTRA_DOMAINS=de.shop.local:german,b2b-shop.local:b2b:website` (each entry `domain[:code[:store|website]]`), followed by `make rebuild-config && make up` and `make sethostip`. nginx serves every domain and hands Magento the run code of the one that was asked for, with Varnish in front or without; the self-signed certificate and the one from `make cert` name them; php-fpm resolves them; `make up` lists them. `make doctor` checks that the store view or website exists and that its base URL is the domain, and prints the `config:set` commands when it is not. The steps are in [docs/INSTALL.md](docs/INSTALL.md#more-domains-multi-store).

### Changed

- **Xdebug is off by default.** Loaded, it slows every request down whether a debug session runs or not: on a Mage-OS 4.2.0 test store in developer mode a page took 125 ms with Xdebug loaded and 73 ms without. The state is now a key in `.env` (`XDEBUG=off|on`) that the php-fpm entrypoint applies at each start, so it survives `make up` and `make rebuild` (it used to fall back to "on" whenever the container was recreated). `make xdebug-on` / `make xdebug-off` set the key and recreate php-fpm only; the `make up` banner shows the state. A `.env` without the key means `off`, so existing projects get faster too.
- `make sethostip` writes every domain of the project, and replaces only lines that end in exactly that name (a dot in the domain used to match any character). The address is the web container's IP only where no port is published (`PUBLISH_PORTS=no`) and `127.0.0.1` everywhere else.
- A `PUBLISH_PORTS` value other than `yes`, `no` or `proxy` stops `make rebuild-config` with a message. Until now it silently published nothing.
- **OPcache is off for the command line** (`opcache.enable_cli = 0`). A `bin/magento` run cannot reuse another run's cache and only paid for filling one: without Xdebug, `bin/magento cache:status` took 318 ms with it and 183 ms without.

### Fixed

- **`make xdebug-off` never worked.** It called `docker-php-ext-disable`, which the PHP image does not have, and stopped with error 127; Xdebug stayed loaded. Present since 1.0.0.
- `make sethostip` on macOS, Windows and WSL wrote the IP of the web container into `/etc/hosts`, an address the host cannot reach there. It writes `127.0.0.1` now, and `make doctor` no longer sends you back to the same command.
- The `flushfront` shell alias never deleted `pub/static/deployed_version.txt`: its path started with a slash.
- The README described Xdebug as running in trigger mode. With the container's `XDEBUG_CONFIG` variable it looks for the IDE on every request and command while it is loaded, which is now what the documentation says.

### Upgrading

- `make rebuild-config && make up` (php-fpm is rebuilt in seconds; the database is kept). Xdebug is then off: `make xdebug-on` when you want to debug, `make xdebug-off` afterwards.
- macOS, Windows, WSL: run `make sethostip` once more if the project's domain did not open the store. It used to write an address the host cannot reach there.
- Nothing changes for the ports of an existing project: `PUBLISH_PORTS=proxy` and `EXTRA_DOMAINS` only act when you set them.

## [1.5.2] - 2026-12-28

What a new store still needed by hand after `make install`, reported from daily use of 1.5.1.

### Fixed

- **php-fpm could not resolve `host.docker.internal` on Linux.** The name is Xdebug's `client_host`, and Xdebug looks for the IDE on every PHP run (the container's `XDEBUG_CONFIG` variable starts a debug session each time). Docker Desktop provides the name, a Linux engine does not, so every request and every `bin/magento` call waited for a lookup that failed: on the test machine a one-line PHP page took 72 ms instead of 6 ms (median of 25 requests) and a `php -r` call 129 ms instead of 25 ms; behind a slow resolver such as a VPN it is seconds. The name now points at the host gateway on Linux too. Xdebug also reaches the IDE from command-line runs on Linux now.
- **`make install` did not connect Magento to Varnish.** With `USE_VARNISH=yes` Varnish stood in front of the store, but Magento kept its built-in page cache and had no purge host, so Varnish cached nothing and was never purged. The install now sets the purge host (`varnish:80`) and Varnish as the page cache application. The end-to-end test used to set both itself, which hid the gap.
- **`make install` ignored the admin of `.env`.** Only `ADMIN_EMAIL` reached the container, so the admin was created as `admin` / `admin123` whatever `ADMIN_USER`, `ADMIN_PASSWORD`, `ADMIN_FIRSTNAME` and `ADMIN_LASTNAME` said.

### Changed

- **`make install` says what it did with the admin two-factor login.** The behaviour is the same: off on a stock Magento, on everywhere else. On Mage-OS it used to stay on by accident (the command named a module Mage-OS does not have, and its failure was hidden); now it stays on by decision, because from 4.x the passkey login of customer accounts (`MageOS_PasskeyAuth`) depends on the two-factor module and would go off with it. The last lines of the install print the state and, where it is on, the exact command that switches it off. The first admin login sends its set-up mail, which Mailpit catches.
- **A new store allows 50 requests to wait for one session** (`max_concurrency`, Magento's default is 6), the value `env.sample.php` has always shown. A slow developer-mode admin page fires more parallel requests than six.
- Smoke test: php-fpm must get `host.docker.internal`, the admin keys and `USE_VARNISH`; full mode resolves the name inside the container. End-to-end test: an admin of its own in `.env`, a real admin login (dashboard on Magento, two-factor page plus mail on Mage-OS), the session setting, and the Varnish connection as `make install` left it.

### Upgrading

- Existing project: `make rebuild-config && make up`. php-fpm is recreated (the name resolves, the admin keys arrive); the database is kept.
- A store that is already installed keeps its Magento settings. With Varnish, connect it once:

  ```bash
  bin/magento setup:config:set --no-interaction --http-cache-hosts=varnish:80
  bin/magento config:set system/full_page_cache/caching_application 2
  bin/magento cache:flush
  ```

  Optional, for the sessions: `bin/magento setup:config:set --no-interaction --session-save-redis-max-concurrency=50`.

## [1.5.1] - 2026-12-28

First release of the 1.5 line. Version 1.5.0 was never released.

Adds Mage-OS 4.2.0 and 4.1.0, moves the php-fpm image from a frozen Composer 2.10 to the current 2.x and keeps it current, and prepares prebuilt php-fpm base images. No Magento matrix changes: Adobe's on-prem requirements for 2.4.6 to 2.4.9 are unchanged since August.

The second half of the release is about daily use: database snapshots (taken automatically before anything that destroys the database), a start that waits until the stack is ready, `make update`, `make create-project`, commands from the host, Mailpit instead of MailHog, browser-trusted HTTPS, several projects side by side on Linux and an optional RabbitMQ.

### Added

- **MageOS 4.2.0** (14 Dec 2026) and **4.1.0** (1 Dec 2026) in `MAGEOS_VERSIONS`. Both stay on the Magento 2.4.9 base with no infrastructure change, so they share the 4.0.0 spec. 4.2.0 moves to Predis 3 and is the only release of the whole matrix that Composer installs without an advisory override (see Notes).
- **`COMPOSER_VERSION`** in `.env` (default `2`): tag of the official `composer` image the binary is copied from. Pin `2.2` (LTS) or an exact version only where a project needs it.
- **Two-stage php-fpm Dockerfile**: `base` (PHP, extensions, Composer, n98; host-independent) and `final` (helper scripts, `www-data` remap). `BASE_IMAGE` selects the local `base` stage or a published image.
- **`PREBUILT_IMAGES` / `PREBUILT_PHP_IMAGE`** in `.env`: start php-fpm from a published base image and build only the final stage (seconds instead of minutes, about 340 MB to download). Default `no` until the bootstrap's own repository is published; a pinned `COMPOSER_VERSION` or `N98_VERSION` falls back to a local build.
- **`.github/workflows/publish-images.yml`**: builds the `base` stage for PHP 8.1 to 8.5 on amd64 and arm64 with Docker's `docker/github-builder` reusable workflow (SBOM, signed provenance) and pushes `<php>` and `<php>-YYYYMMDD` tags to Docker Hub: weekly, on a Dockerfile change, or manually. Skipped until the `DOCKERHUB_USERNAME` repository variable and the `DOCKERHUB_TOKEN` secret exist.
- **Build-time self-test** at the end of the `base` stage: the build fails when a PHP extension Magento requires is missing. The optional PECL extras only warn, unless `STRICT_EXTENSIONS=1` (what CI publishes with).
- **docs/INSTALL.md: "Composer refuses to install: security advisories"**, with the per-release list of affected packages and a scoped override.
- Smoke checks for the prebuilt image selection and for re-configuring over an existing `.env`.
- **Database snapshots.** `make snapshot [NAME=...]`, `make snapshots`, `make snapshot-restore NAME=<name|latest>`: gzipped SQL dumps in `db_dumps/snapshots/`, taken inside the db container (one code path for MariaDB and MySQL). `make kill`, `make rebuild`, `make clean-all` and a restore first save the database to `db_dumps/snapshots/auto/` and print the command that brings it back; the newest 5 are kept (`SNAPSHOT_KEEP`). If that snapshot cannot be written the command stops before anything is removed. A stopped db container is started for the dump, an empty database is skipped, `SNAPSHOT=no` (command line or `.env`) turns it off.
- **Healthchecks** for db, cache, OpenSearch, php-fpm, Mailpit and RabbitMQ. `make init` / `up` / `start` / `rebuild` now return when all of them are healthy (up to 5 minutes, then the unhealthy service is named), so `make install` or a browser can follow at once.
- **`make update`**: pulls the current image behind every tag in `compose.yaml`, rebuilds the local images on their current bases and recreates the containers that changed. The database is kept. Docker never refreshes a tag it already has: on the test machine this moved MariaDB 12.3.3 to 12.3.4 and Valkey 8.1.7 to 8.1.13.
- **`make create-project`**: downloads a new project into `httpdocs/` with the repository, package and version that match `.env` (`mage-os/project-community-edition` at the exact MageOS release, or `magento/project-community-edition` at the newest patch of the chosen line). `REPO=`, `PACKAGE=` and `VERSION=` replace one part each. It removes the `.gitkeep` placeholder, refuses a folder that holds anything else, retries interrupted downloads, and exempts exactly the packages `composer audit` reports from Composer's advisory block (see Notes), printing the list.
- **Host wrappers** `bin/magento`, `bin/composer`, `bin/n98`: run inside php-fpm as `www-data` from any folder; inside `httpdocs/` they run in the matching container folder. Pipes work.
- **`Makefile.local`**: optional, git-ignored file for your own targets, included by the Makefile and listed by `make help`.
- **`make cert`**: browser-trusted HTTPS with mkcert. The web container now picks its certificate at start: `server.crt` / `server.key` from `dockerimages/config/nginx/certs/` when they cover the domain (mkcert, or your own), otherwise a self-signed one it creates once and keeps in that folder. Where mkcert is set up, `make up` renews the certificate and re-issues it after `make setdomain`.
- **`PUBLISH_PORTS`** in `.env`. `no` (Linux only) publishes no host port: every service answers on its container IP, several projects run at once and nothing listens on the LAN. `make up` prints the addresses, the database included.
- **`USE_RABBITMQ=yes`** adds RabbitMQ (`RABBITMQ_VERSION`, default 4.3, what Adobe lists for the current patch of every supported line) with the management UI; `make install` configures Magento for it.
- **`make test-e2e`** (`tests/e2e.sh`): copies the checkout to a temporary folder and takes a real store from `make configure` to about 30 checks (storefront, admin, REST, GraphQL, search, cache, sessions, mail, Varnish, RabbitMQ, wrappers, snapshots). Safe in a configured checkout; not part of CI (10-20 minutes, needs the network).
- **`make test` / `make test-full` refuse to run in a configured checkout.** They delete `.env` and `compose.yaml` as they go.

### Changed

- **Composer follows the latest 2.x** (`composer:2`, 2.11.4 today) instead of the `composer:2.10` pin. That line froze at 2.10.3 in August and missed the security fixes of 2.11.0 to 2.11.4. Adobe's table still lists 2.10; MageOS runs its CI on 2.11.x for Magento 2.4.7 and later.
- **The php-fpm build always resolves its base tags against the registry** (`pull: true` in the generated `compose.yaml`). Docker otherwise prefers a tag already in the local image store, however old: on the test machine a four-week-old `composer:2` would have put 2.11.3 into the image. Offline, use `make start` instead of `make up`.
- **`mageos-latest` preset is MageOS 4.2.0** (was 4.0.0); `tests/fixtures/mageos-4.env` follows.
- **OpenSearch 3.9.0 -> 3.10.1 and 2.19.7 -> 2.19.9** everywhere (both verified with the plugin build layer).
- **Mailpit replaces MailHog** (unmaintained since 2020). Same ports (8025 UI, 1025 SMTP); the service is called `mailpit` and still answers to the hostname `mailhog`. It accepts any SMTP credentials a module is configured with.
- **msmtp replaces mhsendmail and the `sendmail-mailhog` shim.** mhsendmail shipped as an amd64 binary only; msmtp is a Debian package and native on every architecture, arm64 included (not built on arm64 here: the publish workflow will be the first to do it). It is installed as `/usr/sbin/sendmail`, and the Debian `sendmail` MTA the image carried without using it is gone: a stray call can no longer try to deliver mail to the outside.
- **The nginx image no longer contains the domain or a certificate.** `make setdomain` followed by `make up` applies a new domain in seconds, without a rebuild and without touching the database.
- **New Linux setups publish no host ports** (`PUBLISH_PORTS=no`), on a native Docker engine. Existing `.env` files have no such key and keep publishing. macOS, Windows, WSL, Docker Desktop and rootless Docker always publish.
- `make up` / `init` / `rebuild` / `update` remove containers of services that are no longer in `compose.yaml` (`--remove-orphans`).
- **A changed VCL reaches Varnish by itself.** Varnish reads the file once, at start, and Compose does not notice a mounted file changing, so after an update the old VCL stayed loaded until someone restarted the container. The generated `compose.yaml` now carries the VCL's checksum as a label on the varnish service: `make rebuild-config && make up` recreates that one container when the file changed, and leaves it alone when it did not.
- Full smoke mode waits for the healthchecks, as `make up` does, and checks that the database user can create a trigger.
- CI: `actions/checkout` v4 -> v7.0.1, pinned by commit SHA; the new scripts are in the shellcheck job.
- README, CLAUDE.md and INSTALL.md updated for all of the above.

### Fixed

- **`make configure` over an existing `.env` kept the old cache and Varnish tags.** The Makefile exports the previous `.env`, and the configurator took `REDIS_VERSION` / `VALKEY_VERSION` / `VARNISH_VERSION` from it instead of the matrix: moving a MageOS checkout to Magento 2.4.9 produced Valkey 8.1 + Varnish 7.7 instead of 9 + 8. Matrix-derived keys are now re-derived; a value given on the command line still wins.
- **Varnish answered "503 Backend fetch failed" for 15 to 25 seconds after every start.** The VCL carried a health probe (one check every 5s, 3 good ones needed after a start, 5 after an outage), which on a single-backend dev stack only delays the first page: measured 17s after `make start`, 19s after `make up`, 21s after php-fpm came back from an outage, and the same window after `make install`. The probe is gone; the same three cases now answer in 1.3s, 3.6s and 0.4s. Cache hits, purges and stale delivery while the backend is down are unchanged.
- **`make install` failed on MySQL 8.4** with error 1419 ("You do not have the SUPER privilege and binary logging is enabled") when Magento 2.4.8 created its indexer triggers. MySQL writes a binary log by default, which a dev database has no use for; `server.cnf` now turns it off (`skip-log-bin`). Imports of dumps with triggers or functions are fixed the same way. MariaDB never had the problem.
- **Varnish could exit at start (code 2, "VCL compilation failed").** It resolves the VCL's host names while loading the file, and it was started next to the web container instead of after it: when Varnish won that race, the name `web` did not exist yet. Before, the result was a silently dead Varnish and a 502; with the new start that waits, it is a failed `make up` (it failed the full smoke test in CI once). Varnish now starts after `web`.
- **Varnish kept nginx's own 404 for ten hours.** Opening the site before the code was in `httpdocs/` cached nginx's "404 Not Found" (no cache headers, so `default_ttl` applied), and the store stayed hidden behind it after `make install`. A 404 without Magento's tag header is no longer cached; Magento's own 404 page is unaffected.
- **docs/INSTALL.md, Scenario A / B**: `composer create-project ... .` fails on a fresh clone because of `httpdocs/.gitkeep`. Both scenarios now use `make create-project`, which removes the placeholder.
- `init.sh`: the "is this subnet routed on the host" check ran `ip route | grep -q` under `pipefail`, where an early `grep` exit can fail the pipeline and report a used subnet as free.

### Upgrading

- Existing project: `make rebuild-config && make up`. The database is kept. What changes:
  - php-fpm is rebuilt once from the `base` stage (minutes): current Composer, msmtp instead of mhsendmail. Until then `mail()` fails, because the mounted `php-fpm.ini` already points at the new sendmail.
  - MailHog is replaced by Mailpit (the old container is removed).
  - The web image is rebuilt (seconds) and creates a new self-signed certificate: the browser asks once more, or run `make cert`.
  - Host ports stay as they were. To free them on Linux add `PUBLISH_PORTS=no` to `.env` first; database clients and bookmarks then use the addresses `make up` prints.
  - The database and Varnish containers are recreated, which loads the new `server.cnf` and the new VCL (both files are mounted, not baked into an image). With MySQL, binary log files already in the volume stay there, unused.
- Checked on a project created with 1.4.0: 13 seconds once the images are built, the data still there, MailHog gone, ports unchanged.
- `make kill` / `make rebuild` now take a moment longer on a large database, for the automatic snapshot. `SNAPSHOT=no` restores the old behaviour.

### Notes

- **Composer 2.9+ blocks packages with security advisories**, and every release in the matrix except MageOS 4.2.0 pins at least one (Predis 2.x on Magento 2.4.9 and MageOS 3.x / 4.0 / 4.1, `web-token/jwt-framework` on 2.4.8 and MageOS 2.3, more on 2.4.6 / 2.4.7). `make create-project` handles it; by hand, `create-project` needs `--no-blocking` there, followed by a per-project `policy.advisories.ignore`. The stack deliberately does not switch the check off. `composer install` from a lock file is not affected.
- Snapshots are logical dumps. They restore onto the same or a newer database version; MariaDB 11.5+ dumps use collations that MySQL and MariaDB before 10.10 do not know.
- Magento 2.4.10 is still alpha (alpha1, 13 Oct 2026) and stays out of the matrix.

## [1.4.0] - 2026-11-10

Adds Mage-OS 4.0.0 and 3.6.0 (both on the Magento 2.4.9 base) and tracks the October / November 2026 upstream state. No Magento matrix changes: Adobe's 2.4.6 to 2.4.9 requirements are unchanged since August.

### Added

- **MageOS 4.0.0** (30 Oct 2026) in `MAGEOS_VERSIONS`. A MageOS-only feature major on the same Magento 2.4.9 base as 3.6.0 (Mago AI assistant, SEO / AEO / FAQ modules, passkey login, product feeds, extension directory, MSI overhaul, all off by default). Upstream states "no infrastructure changes", so it shares the 3.x spec: PHP 8.3 / 8.4 / 8.5 (8.4 recommended, MageOS CI), MariaDB 11.4 / 11.8 / 12.3, MySQL 8.4, OpenSearch 2.19 / 3.0 / 3.9, Valkey 8.1, Redis 8.2, Varnish 7.7. Its metapackage requires n98-magerun2 10.x in `vendor/`; the baked phar is 10.x on every PHP from 8.2 up, so nothing changes in the image.
- **MageOS 3.6.0** (14 Oct 2026): security release porting Adobe's October isolated patch (APSB26-153). Same spec as the rest of 3.x.
- **New fixture `tests/fixtures/mageos-4.env`** (4.0.0, PHP 8.5, MariaDB 12.3, OpenSearch 3.9.0, Varnish on). `mageos-3.env` moves to 3.6.0.

### Changed

- **`mageos-latest` preset is MageOS 4.0.0** (was 3.5.0). With 4.0.0 the whole 3.x line reached end of life upstream; the 3.x rows stay in the matrix for pinned projects.
- **OpenSearch 2.19.6 -> 2.19.7** everywhere (latest 2.19.x; verified with the plugin build layer).
- README matrix / presets tables, CLAUDE.md and INSTALL.md updated for the 4.x line.

### Notes

- Adobe shipped 2.4.10-alpha1 on 13 Oct 2026 (PHP 8.5, MariaDB 12.3, OpenSearch 3.7+, Valkey 9, Varnish 9, Composer 2.10.2+). Deliberately not in the matrix yet: it is a pre-release, Varnish 9 is unvalidated against the shipped VCL, and the MageOS mirror does not carry it.
- No new Adobe `-pN` releases; the October fix (APSB26-153, CVSS 10 RCE) shipped as isolated patch zips for 2.4.6 to 2.4.9 and is bundled in MageOS 3.6.0+.

## [1.3.2] - 2026-10-14

Mail fix: Magento 2.4.8+ (Symfony Mailer) could not send any email through MailHog from the php-fpm container.

### Fixed

- **Outgoing mail broken on Magento >= 2.4.8 and every MageOS release.** Magento 2.4.8 replaced Laminas Mail with Symfony Mailer, whose `SendmailTransport` refuses a `sendmail_path` that lacks `-t` / `-bs` and then invokes it as `<cmd> -i -f<sender> <recipients>`. The image pointed `sendmail_path` straight at `mhsendmail --smtp-addr=...`, and mhsendmail v0.2.0 aborts on any flag it does not know, so every `createCustomer`, password reset and `OrderSender` call died with `InvalidArgumentException: Unsupported sendmail command flags` in `var/log/exception.log`. New `bin/sendmail-mailhog` shim (baked into the php-fpm image) strips the classic sendmail switches (`-t`, `-i`, `-oi`, `-o*`, `-bs`) and forwards sender, recipients and the message on stdin to mhsendmail; `php-fpm.ini` now sets `sendmail_path = "/usr/local/bin/sendmail-mailhog -t -i"`. PHP `mail()` on Magento <= 2.4.7 keeps working through the same shim (recipients from the headers). `MAILHOG_ADDR` env var overrides the SMTP target. No change to `env.php` or Magento config is needed. Existing projects: `docker compose build php-fpm && docker compose up -d php-fpm` (not `make rebuild`, which drops the DB).

## [1.3.1] - 2026-10-12

Permissions fix: the container users now carry the host user's UID/GID, so `httpdocs/` is editable from both sides on any Linux uid and on macOS.

### Fixed

- **Container users now match the host user.** `make configure` records `HOST_UID` / `HOST_GID` in `.env` (from `id -u` / `id -g`; fallback `1000:1000` for root or native Windows) and compose passes them as `USER_UID` / `USER_GID` build args. `www-data` (php-fpm), the `nginx` worker user (web) and `node` (nodejs) are remapped with `groupmod -o` / `usermod -o`, so macOS ids like `501:20` work even when the gid already exists in the image. Files under `httpdocs/` carry the same owner inside and outside the containers; a host with uid 1001 no longer ends up with code it cannot edit. The php-fpm entrypoint no longer chowns the `httpdocs/` and `db_dumps/` bind mounts (it used to rewrite their owner on the host to 1000); only the `.composer` named volume is chowned. The Node image finally applies its `USER_UID` / `USER_GID` args (they were declared but ignored, and compose hardcoded 1000) and the bind-mounted `nodejs/passwd` override is gone; `node`'s home is `/home/node` again instead of `httpdocs/`. Older `.env` files without the keys keep `1000:1000`. The php-fpm Dockerfile's `usermod ... || true` chain, which hid remap failures, is replaced by a strict `set -eux` block that prints `id www-data` at build time. `make test` asserts the rendered build args equal the `.env` ids.

### Changed

- **Rebuilding on an existing project**: after pulling, re-run `make configure` (or add `HOST_UID` / `HOST_GID` to `.env`), then `make rebuild-config`, `docker compose build php-fpm web nodejs`, `make stop && make up`. Files the old container wrote as uid 1000 on a non-1000 host need a one-time `sudo chown -R $(id -u):$(id -g) httpdocs`.

## [1.3.0] - 2026-10-05

Tracks the Adobe and MageOS releases between June and October 2026: the MageOS 3.x line (Magento 2.4.9 rebuild), PHP 8.5 as Adobe's certified runtime on 2.4.9, MariaDB 12.3, OpenSearch 3.9, Composer 2.10. Backward compatibility is kept down to Magento 2.4.6 / MageOS 2.0.

### Added

- **MageOS 3.x in the matrix**: `3.0.0`, `3.1.0`, `3.2.0`, `3.3.0`, `3.4.0` and `3.5.0` (all rebuilt on Magento 2.4.9; the certified stack did not change between them, so they share one spec: PHP 8.3 / 8.4 / 8.5 with 8.4 recommended, MariaDB 11.4 / 11.8 / 12.3, MySQL 8.4, OpenSearch 2.19 / 3.0 / 3.9, Valkey 8.1 recommended with Redis 8.2 still selectable, Varnish 7.7). 3.5.0 (8 Sep 2026) bundles Adobe's 2026 isolated security patches including the APSB26-146 hotfix. MageOS patches only its latest branch.
- **OpenSearch 3.9.0** (current latest minor) offered on every release that allows OpenSearch 3; it is the recommended default on 2.4.8, 2.4.9 and MageOS 3.x. Adobe lists OpenSearch by major version only and recommends the latest minor. 3.0.0 stays selectable so existing `.env` files keep validating.
- **MariaDB 12.3** on 2.4.9 (Adobe's on-prem table now lists 12.3 only; 11.8 kept from the Cloud table) and MageOS 3.x (recommended there).
- **PHP 8.5 is the recommended version on 2.4.9** (Adobe certifies 8.5 only; 8.4 is upgrade-only). The php-fpm image already handled the built-in OPcache on 8.5; every PECL extension in the image (xdebug 3.5, imagick 3.8.1, phpredis 6.3, igbinary, msgpack, mailparse, oauth, yaml) now has an 8.5-capable release.
- **`N98_VERSION` variable** (`.env`, compose build arg, Dockerfile ARG). `auto` (the default) downloads the latest n98-magerun2 phar except on PHP 8.1, where it pins 9.5.1 because n98 10.x (Aug 2026) requires PHP 8.2+. Set an explicit version to pin. The build now runs `n98-magerun2 --version` so an incompatible phar fails the image build instead of the first shell.
- **New preset `mageos-legacy`**: MageOS 2.3.0 (final 2.x, Magento 2.4.8-p5 base) + PHP 8.4 + MariaDB 11.8 + OpenSearch 3.0 + Valkey 8.1 + Varnish 7.7.
- **New fixture `tests/fixtures/mageos-3.env`**: MageOS 3.5.0 on PHP 8.5 / MariaDB 12.3 / OpenSearch 3.9.0, so the 3.x matrix row and the PHP 8.5 image build are covered by `make test` / `make test-full`.

### Fixed

- **OpenSearch plugins were never installed.** `compose.yaml` passed an `OPENSEARCH_PLUGINS=analysis-icu,analysis-phonetic` env var, but the official `opensearchproject/opensearch` image has no such hook, so every stack so far ran without the two plugins Magento requires. The service is now built from `dockerimages/config/opensearch/Dockerfile`, a thin layer over the official image that runs `opensearch-plugin install` at build time (verified on 2.19.6 and 3.9.0). Existing projects pick it up on the next `make rebuild-config && make rebuild` (or `docker compose build opensearch`).

### Changed

- **Varnish 8 on 2.4.8** (was 7.7). Adobe's current 2.4.8-p5 column lists Varnish 8 like every other current patch line; 7.7 only appears on the previous patches.
- **MariaDB 10.6 dropped from 2.4.8** (Adobe 2.4.8-p5 lists 11.4 / 11.8).
- **MariaDB 11.4 dropped from 2.4.9, 11.8 dropped from 2.4.6** (tracking the current Adobe columns: 2.4.9 = 12.3 / 11.8, 2.4.6-p15 = 10.11).
- **OpenSearch 2.19.0 replaced by 2.19.6** everywhere (latest 2.19.x).
- **Composer image 2.9 -> 2.10** (Adobe lists 2.10 on every 2.4.x line, MageOS 3.x certifies 2.10.2). Default `PHP_VERSION` build ARG 8.3 -> 8.4.
- **nginx 1.28 -> 1.30** (Adobe's current table).
- **Presets refreshed**: `magento-latest` = 2.4.9 + PHP 8.5 + MariaDB 12.3 + OpenSearch 3.9; `magento-current` = 2.4.8 + OpenSearch 3.9 + Varnish 8; `magento-legacy` = 2.4.6 + OpenSearch 2.19.6 (unchanged otherwise); `mageos-latest` = MageOS 3.5.0 + PHP 8.4 + MariaDB 12.3 + OpenSearch 3.9.
- **Fixtures refreshed**: `magento-249.env` on PHP 8.5 / MariaDB 12.3 / OpenSearch 3.9.0; `minimal.env` and `full-stack.env` on OpenSearch 2.19.6.
- **Matrix comments and README table rewritten** to the current Adobe per-patch columns (the README table still described the pre-1.2.0 matrix). Documents Adobe's new cadence: one `-pN` composer release per year in May plus monthly isolated patch zips, so the Magento matrix keys stay put and only the rows move.

### Notes

- 2.4.6 left regular support on 11 Aug 2026 (extended support to 31 Aug 2027). It stays in the matrix; the `php:8.1` image is frozen at 8.1.34 (PHP 8.1 is EOL), so prefer PHP 8.2 there.
- Adobe Commerce 2.4.10-alpha is scheduled for 13 Oct 2026 with no published requirements yet; it is not in the matrix.

## [1.2.0] - 2026-05-29

Tracks Adobe's May 2026 system-requirements refresh: Valkey replaces Redis across the certified 2.4.x line, MariaDB 11.8 is added, MySQL 8.0 hits EOS, Varnish bumps to 8 on most releases.

### Added

- **Valkey as the default cache backend** on every release where Adobe now certifies it (2.4.6-p11+, 2.4.7-p5+, 2.4.8 all patches, 2.4.9). New `CACHE_ENGINE` variable in `.env` (`redis` | `valkey`) drives the choice; the wizard asks it as a new Q5.5, defaulting to `valkey`. On 2.4.9 the question is skipped entirely: Adobe dropped Redis from the certified matrix, so `CACHE_ENGINE=valkey` is forced. The Docker service NAME stays `redis` in both branches so phpredis hostnames in `app/etc/env.php` keep working unchanged (Valkey is RESP-protocol-compatible). New `VALKEY_VERSION` env var, auto-selected from the per-release matrix.
- **`render-compose.sh` branches on `CACHE_ENGINE`** to swap the image (`valkey/valkey:${VALKEY_VERSION}-alpine` vs `redis:${REDIS_VERSION}-alpine`) and the healthcheck (`valkey-cli ping` vs `redis-cli ping`). Both image versions are written to `.env` so flipping the engine after the fact only takes editing one line.
- **MariaDB 11.8** added to the matrix for 2.4.6, 2.4.7, 2.4.8, 2.4.9 and MageOS 2.2.x / 2.3.0 (tracking Adobe's 2.4.6-p13+ / 2.4.7-p10 / 2.4.8-all certification). 2.4.9 keeps 11.4 alongside.
- **Varnish 8** on 2.4.6 / 2.4.7 / 2.4.9 (tracks Adobe's 2.4.6-p15 / 2.4.7-p10 / 2.4.9 on-prem matrix). 2.4.8 stays on 7.7 (Adobe deliberately did not bump 2.4.8 - documented VCL behavior difference). MageOS 2.2.x / 2.3.0 stay on 7.7 (MageOS upstream not on Varnish 8 yet).
- **New preset `magento-current`**: Magento 2.4.8 + PHP 8.4 + MariaDB 11.8 + OpenSearch 3.0 + Valkey 8.1 + Varnish 7.7. The "production today" baseline, between `magento-latest` (2.4.9 bleeding edge) and `magento-legacy` (2.4.6 pre-Valkey). Surfaced by `make presets` and the Quick wizard.
- **New fixture `tests/fixtures/valkey.env`**: exercises `CACHE_ENGINE=valkey` explicitly on 2.4.7 (a release where both engines are available), so the validator's "valkey on a both-engines release" path stays covered in CI.

### Changed

- **MySQL dropped from 2.4.6 and 2.4.7 entirely** (Adobe on-prem no longer certifies any MySQL version after MySQL 8.0 EOS, 30 Apr 2026). The wizard auto-picks MariaDB on those releases and explains why; `CONFIG_FILE` validation rejects `DB_ENGINE=mysql` with a clear error.
- **MySQL 8.0 dropped from 2.4.8, 2.4.9 and every MageOS release** (EOS reached). Only MySQL 8.4 remains on the releases that still offer MySQL.
- **OpenSearch tightened** to track Adobe's current per-patch table:
  - 2.4.6: 2.5.0 / 2.12.0 -> 2.19.0 / 3.0.0
  - 2.4.7: 2.12.0 / 2.19.0 -> 2.19.0 / 3.0.0
  - 2.4.8: 2.12.0 / 2.19.0 / 3.0.0 -> 2.19.0 / 3.0.0 (drop 2.12)
  - 2.4.9: 2.19.0 / 3.0.0 -> 3.0.0 only
- **MariaDB 10.4 dropped from 2.4.6** (Adobe last certified it on 2.4.6-p10; current 2.4.6-p15 is 10.11+).
- **MariaDB 10.6 dropped from 2.4.7** (Adobe 2.4.7-p10 baseline is 10.11+).
- **PHP 8.2 dropped from MageOS** (MageOS upstream removed it from their matrix in May 2026; 8.3 and 8.4 remain).
- **Presets updated** to the new matrix:
  - `magento-latest`: MariaDB 11.4 -> 11.8, Varnish 7.7 -> 8, explicit `CACHE_ENGINE=valkey`, `VALKEY_VERSION=9`. Description string updated.
  - `magento-legacy`: MariaDB 10.6 -> 10.11, OpenSearch 2.5 -> 2.19, Varnish 7.1 -> 8, explicit `CACHE_ENGINE=redis` (legacy path). Description string updated.
  - `mageos-latest`: MariaDB 11.4 -> 11.8, explicit `CACHE_ENGINE=valkey`. Description string updated.
- **Test fixtures updated** to match the new matrix:
  - `minimal.env`: MariaDB 10.6 -> 10.11, OpenSearch 2.12 -> 2.19, add `CACHE_ENGINE=redis` (exercises Redis path).
  - `full-stack.env`: add `CACHE_ENGINE=valkey`.
  - `mageos.env`: add `CACHE_ENGINE=valkey`.
  - `magento-249.env`: MariaDB 11.4 -> 11.8, deliberately omit `CACHE_ENGINE` to exercise the auto-default path in the validator.

### Removed

- Stale comment in `render-compose.sh` pointing at `valkey/valkey:8-alpine` as a "drop-in" replacement - the renderer now handles Valkey natively, so the comment is obsolete.

### Notes

- **Not yet certified, deliberately deferred**: MariaDB 12.3 (Adobe says "compatibility will be confirmed following the official release of MariaDB 12.3, anticipated in the May-June timeframe" - we wait for confirmation); RabbitMQ 4.2 (stack does not ship RabbitMQ at all today); Composer 2.9.3+ explicit pin (the `composer:2.9` image already resolves to the current 2.9.x).
- **PHP 8.5 on 2.4.8**: Adobe certifies PHP 8.4 / 8.3 only on 2.4.8 - PHP 8.5 stays exclusive to 2.4.9.
- **No service rename**: the cache container is still named `redis` in `compose.yaml` even when running Valkey. Renaming would force every existing `env.php` to update - intentional trade-off.

## [1.1.0] - 2026-05-20

### Added

- Curated stack presets under `dockerimages/templates/`. Each preset is a stack-only `.env` fragment (no `PROJECT_NAME` / `SITE_HOST` / `USE_NODE`; those stay per-project) with a leading `# Description:` line that the wizard surfaces in the menu. Three presets ship:
  - `magento-latest`: Magento 2.4.9 + PHP 8.4 + MariaDB 11.4 + OpenSearch 3.0 + Varnish.
  - `magento-legacy`: Magento 2.4.6 + PHP 8.2 + MariaDB 10.6 + OpenSearch 2.5 + Varnish.
  - `mageos-latest`: MageOS 2.3.0 + PHP 8.4 + MariaDB 11.4 + OpenSearch 3.0 + Varnish.
- `make configure` now opens with a **Quick / Custom** menu. *Quick* shows the preset list and asks only for project name + Node; picking *Custom* from inside the preset menu falls through into the original eight-question wizard, so a misclick never forces an abort. *Custom* from the top-level menu goes straight into the full wizard. Both paths converge on the existing CONFIG_FILE validation block by composing a synthetic config file on the fly: the compatibility-matrix validation stays single-sourced.
- `PRESET=<name>` bypass for `make configure`: skips the menu and loads a preset directly. With `PROJECT_NAME=…`, `DOMAIN=…` and `USE_NODE=yes|no` also supplied, the entire setup runs zero-prompt, suitable for scripted onboarding and CI. Bad preset names fail fast with the preset list printed to stderr.
- `make presets` target (and `init.sh --list-presets` for direct invocation) prints the shipped presets with their `# Description:` lines. The `--list-presets` entry point short-circuits before banner / OS detection so it has no side effects.
- `tests/smoke.sh` exercises every preset under `dockerimages/templates/*.env` via the `PRESET=` entry point on top of the existing fixtures. Catches matrix drift: a matrix change in `init.sh` that invalidates a shipped preset (or vice versa) now fails CI on the fast job.
- `docs/INSTALL.md`, `README.md` and `CLAUDE.md` updated with the three setup paths (Quick wizard, `PRESET=` bypass, `FILE=` config), the shipped-presets table and the `dockerimages/templates/` row in the "files that matter" reference.

### Changed

- `make configure` help text now documents `PRESET=`, `PROJECT_NAME=`, `DOMAIN=`, `USE_NODE=` and `FILE=` as alternative non-interactive entry points.

### Fixed

- CI: `tests/smoke.sh --full` now pre-creates the shared `magento-composer-cache` external Docker volume before each fixture so the full job no longer races against `make ensure-volumes` on a clean runner.
- Removed unused `TEMPLATES` variable from `dockerimages/bin/render-compose.sh` (left over from the renderer's earlier templated-fragment iteration; the current renderer reads templates inline).

## [1.0.0] - 2026-05-17

First public release.

### Added

- Interactive `make configure` initializer with a curated compatibility matrix for Magento Open Source 2.4.6 / 2.4.7 / 2.4.8 / 2.4.9 and MageOS 2.3.0 / 2.2.2 / 2.2.1 / 2.2.0 / 2.1.0 / 2.0.0: only valid PHP / database / OpenSearch combinations are offered for each release. The MageOS line tracks the official compatibility matrix at https://mage-os.org/get-started/system-requirements/: PHP 8.2-8.4 (recommended 8.4 for 2.3.0, 8.3 for older 2.x), MariaDB 10.6 / 10.11 / 11.4, MySQL 8.0 / 8.4, OpenSearch 2.12 / 2.19 / 3.0 (2.3.0 is the rebuild of the Magento 2.4.8-p5 codebase and is the final 2.x release before MageOS 3.0; 2.2.x rebuilds 2.4.8; 2.0 / 2.1 track 2.4.8-p3). For MageOS 2.2.x and 2.3.0 the interactive flow surfaces an extra hint that OpenSearch 3 is the preferred engine for new installations. Magento 2.4.9 tightens supported versions significantly: PHP 8.4 / 8.5 only (PHP 8.3 is upgrade-only and not offered for fresh installs), MariaDB 11.4 only, MySQL 8.4 only, and OpenSearch 3.x recommended (OpenSearch 2.19 kept as a migration path).
- Redis and Varnish image tags are auto-selected per Magento / MageOS release from the same compatibility matrix that drives PHP / DB / OpenSearch (no extra prompt). The matrix follows Adobe's and MageOS's published system requirements: Magento 2.4.6 → Redis 7.0 / Varnish 7.1, 2.4.7 → 7.2 / 7.4, 2.4.8 → 7.4 / 7.6, 2.4.9 → 7.4 / 7.7; MageOS 2.0 / 2.1 → 7.4 / 7.6, MageOS 2.2.x and 2.3.0 → 7.4 / 7.7. The selected tags are written into `.env` as `REDIS_VERSION` / `VARNISH_VERSION` so they can be overridden by hand if needed.
- Pinned remaining service versions to match the MageOS recommended baseline: nginx 1.28, Composer 2.9. The Redis service block in the generated `compose.yaml` carries a comment pointing at `valkey/valkey:8-alpine` as a drop-in replacement for Redis.
- PHP-FPM image bundles the `redis` PECL extension (phpredis). Magento can use Predis as a pure-PHP fallback but the C extension is significantly faster and matches what production stacks usually run.
- Non-interactive mode for `make configure` via `FILE=path/to/answers.env` (or `CONFIG_FILE=…` env var). Validates all keys against the compatibility matrix before writing `.env`, so misconfigured fixtures fail fast.
- OpenSearch version selectable per Magento release (e.g. 2.4.8 → 2.12 / 2.19 / 3.0). Images come from the official `opensearchproject/opensearch` Docker Hub registry; the `analysis-icu` and `analysis-phonetic` plugins required by Magento are installed automatically on first start via the `OPENSEARCH_PLUGINS` env var. The container ships with `stop_grace_period: 5s` so `make stop` is snappy when frequently switching between projects.
- Auto-detection of the host OS: static container IPs on Linux, service-name DNS + `host.docker.internal` on macOS / Windows / WSL2.
- Auto-detection of free `10.10.X.0/24` subnets on Linux. The third octet varies between projects; the last octet is fixed by service (db = `.2`, php-fpm = `.5`, varnish = `.10`, …) so muscle memory is preserved.
- `make sethostip`: writes the running container's IP into `/etc/hosts` and replaces stale entries on re-runs.
- `make setdomain DOMAIN=…`: updates `.env` and re-renders `compose.yaml` in place.
- `make check-images`: queries Docker Hub for available OpenSearch tags. Useful when extending the compatibility matrix as new versions land.
- Optional Varnish 7 service with Magento 2 VCL, automatically rewiring the nginx vhost between "direct" and "Varnish-fronted" modes. The vhost uses Docker's embedded resolver (`127.0.0.11`) and a variable in `proxy_pass`, so the upstream is resolved lazily on first request: nginx no longer crashes when Varnish isn't yet registered in Docker DNS at boot.
- Optional Node.js 22 service with Vite HMR port exposed.
- PHP-FPM image with Composer 2, n98-magerun2, Xdebug 3 (zero-config), ImageMagick, MailHog handler, sudoers for `www-data`, persistent `.bash_history` mounted live.
- Magento workflow targets: `make install`, `make import-db [FILE=path]`, `make composer-install`, `make compile`, `make reindex`, `make cache-flush`, `make static-deploy`.
- DB tooling: `make db-export`, `make db-cli`, `make redis-flush`.
- Container lifecycle parity with the original `project` script: `init`, `up`, `start`, `stop`, `restart`, `kill`, `rebuild`. The `init` / `up` / `start` / `rebuild` targets depend on `ensure-volumes`, which idempotently creates the shared `magento-composer-cache` external Docker volume so the Composer download cache survives across projects and across `make kill`. (External volumes are not touched by `docker compose down -v`.)
- `make xdebug-on` / `make xdebug-off` / `make xdebug-status`: toggle Xdebug at runtime by re-registering or unloading the `zend_extension` (not just flipping `xdebug.mode`), so there is zero engine instrumentation overhead when off. State is per-running-container and resets on `make rebuild` / container recreation.
- PHP-FPM extension list adapts to the PHP version chosen by the configurator: `pspell` is skipped on PHP 8.4+ (removed from PHP core), and `opcache` is skipped on PHP 8.5+ (statically built into the binary). This makes Magento 2.4.9 / PHP 8.5 builds work out of the box.
- `.shellcheckrc` with per-rule justifications (nameref false positives, intentional word-splitting in `parse_kv`, dynamic `source` of `CONFIG_FILE`/`ENV_FILE`, `envsubst` single-quote idiom) so the CI `shell-lint` job is deterministic and new shell scripts inherit full strictness.
- `tests/smoke.sh`: fast and full smoke tests covering minimal, full-stack (Varnish + Node), MageOS, and Magento 2.4.9 configurations. Wrapped by `make test` and `make test-full`.
- GitHub Actions workflow (`smoke-test`): runs fast smoke + shellcheck on every push and PR; full smoke on pushes to `main`.
- `docs/INSTALL.md`: step-by-step walkthroughs of the three setup scenarios (fresh Magento, fresh MageOS, clone existing project). Fresh installs use `composer create-project … .` (current directory) so the codebase lands straight in `/var/www/html` with no folder-flattening step. Includes a note on the Magento Marketplace `auth.json` workflow: after `composer create-project` saves credentials to `/var/www/.composer/auth.json`, copy them into the project root (`cp ../.composer/auth.json .`) so subsequent `composer require` / `composer update` runs don't re-prompt.
- `CLAUDE.md`: guidance for AI coding agents (Claude Code, etc.) on helping users with the stack (diagnostic order, destructive-command warnings, common requests).
