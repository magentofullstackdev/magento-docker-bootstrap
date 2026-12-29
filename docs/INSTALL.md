# Installation Guide

This guide walks through three common ways to get Magento or MageOS code into your fresh `magento-docker-bootstrap` checkout.

For a quick overview of the stack itself, see the [main README](../README.md). Once your code is in place, the [command reference](../README.md#command-reference) covers day-to-day operations.


You have three paths, all driven from the Makefile:

| Goal | Command | Prerequisite |
|---|---|---|
| Fresh Magento / MageOS install | `make new`, or step by step: `make create-project`, then `make install` | `httpdocs/` is empty |
| Existing project, no DB | `make composer-install` | code already in `httpdocs/`, no DB needed |
| Existing project + DB dump | `make import-db` | `db_dumps/latest_dbdump.sql.gz` present |

> **What does "code in `httpdocs/`" mean?**
> Magento's project root — the folder that contains `composer.json`, `bin/`, `app/`, `pub/`, `vendor/`, etc. — must sit **directly inside `httpdocs/`**, not nested in a subfolder. So you should end up with `httpdocs/composer.json`, `httpdocs/bin/magento`, `httpdocs/pub/index.php`. If your `composer.json` is at `httpdocs/magento2/composer.json`, the stack won't find it.

The three scenarios below show, step by step, how to get to that state.

### Scenario A — fresh Magento Open Source / Adobe Commerce install

You have nothing yet and want to start from scratch. In one command:

```bash
make new             # answer the questions, then it builds, downloads and installs
make sethostip
```

`make new PRESET=magento-latest PROJECT_NAME=myshop` asks nothing (`make presets` lists the presets). `SAMPLE_DATA=yes` adds the [sample catalog](#sample-data), and `REPO=`, `PACKAGE=`, `VERSION=` are handed on to the download as described below. It refuses to start when `httpdocs/` holds anything or, with `PRESET=`, when the checkout is already configured. When a step stops, its message says how to go on; the rest of this section is those steps one by one:

```bash
make configure       # answer the questions, pick the Magento version
make init            # build images and start containers (first run only)
make create-project  # download Magento into httpdocs/
make install         # runs setup:install with the values from .env
make sethostip
```

Open `https://<your-domain>` and you're done.

`make create-project` takes the repository, the package and the version from your configuration. For Magento that is `magento/project-community-edition` from `repo.magento.com`, at the newest patch of the release line you picked (`2.4.8` installs `2.4.8-p5`). Each part can be replaced on the command line:

```bash
make create-project PACKAGE=magento/project-enterprise-edition    # Adobe Commerce (on-premise or Cloud codebase)
make create-project VERSION=2.4.8-p3                              # one exact patch
make create-project REPO=https://mirror.mage-os.org/              # Magento Open Source without Marketplace keys
```

The download takes 5-15 minutes the first time; later projects reuse the shared Composer cache. Files land owned by your host user: `www-data` inside the container carries your `HOST_UID` / `HOST_GID` from `.env`, so you can edit them from the host or the container alike.

**Marketplace keys.** `repo.magento.com` asks for a username and a password: your **public key** and **private key** from [https://commercemarketplace.adobe.com](https://commercemarketplace.adobe.com/customer/accessKeys/) (free signup, then *My Profile -> Marketplace -> Access Keys -> Create A New Access Key*). When prompted, accept the offer to save the credentials: they land in `/var/www/.composer/auth.json`, on the `magento-composer-cache` volume that every project on this machine shares, so you type them once. The Mage-OS mirror in the last example above serves the same Magento Open Source packages without keys.

> **Heads-up: auth.json copy step.** Later `composer require` / `composer update` runs may still prompt for the same credentials, because some Composer code paths only look at a project-local `auth.json`. The one-time fix, inside the container (`make shell`):
>
> ```bash
> cd /var/www/html
> cp ../.composer/auth.json .
> ```
>
> The file is git-ignored by Magento's default `.gitignore`, but double-check before committing.

**Security advisories.** Composer refuses packages with a known security advisory, and every Magento release pins at least one. `make create-project` deals with it: it lists the affected packages and exempts exactly those in the new project's `composer.json`, so `composer require` and `composer update` keep working. What that means and when to remove it is in [Composer refuses to install: security advisories](#composer-refuses-to-install-security-advisories).

**By hand.** The same thing without the helper, inside the container (`make shell`), if you want full control over the Composer command:

```bash
rm -f .gitkeep       # Composer only installs into an empty directory
composer create-project --no-blocking --repository-url=https://repo.magento.com/ \
    magento/project-community-edition .
```

then continue with step 2 of the advisories section. For more on the `composer create-project` step itself, see Adobe's official guide: [Install Adobe Commerce / Magento Open Source via Composer](https://experienceleague.adobe.com/en/docs/commerce-operations/installation-guide/composer).

### Scenario B — fresh MageOS install

Same as Scenario A but using the open MageOS distribution, which doesn't require Adobe Marketplace credentials. In one command: `make new PRESET=mageos-latest PROJECT_NAME=myshop`, then `make sethostip`. Step by step:

```bash
make configure       # at the "platform" question, choose MageOS
make init
make create-project  # mage-os/project-community-edition from repo.mage-os.org
make install
make sethostip
```

`make create-project` installs exactly the MageOS release you picked in `make configure` (`MAGENTO_VERSION` in `.env`), so the code and the stack around it always match.

> Pick the newest release (4.2.0 at the time of writing, built on Magento 2.4.9) for a new project: MageOS only patches its latest branch. Choose `2.3.0` only if you need the final Magento 2.4.8-based line. Note that Adobe now ships monthly isolated security patches instead of new `-pN` releases; MageOS 3.1.0+ and 4.x bundle them for you.

> MageOS 4.2.0 needs no advisory exemption. An older release (4.1.0, 4.0.0, 3.x, 2.x) pins dependencies with security advisories; `make create-project` exempts exactly those, see [Composer refuses to install: security advisories](#composer-refuses-to-install-security-advisories).

> **Admin login.** On MageOS the admin asks for a second factor, as MageOS ships it: the first login sends a set-up mail, which Mailpit catches. `make install` ends with the command that switches it off. From 4.x that command also disables `MageOS_PasskeyAuth`, the passkey login of customer accounts, because it depends on the two-factor module; that is why the stack leaves the choice to you. On Magento (Scenario A) `make install` switches the two-factor login off by itself.

By hand, inside the container (`make shell`): `rm -f .gitkeep`, then `composer create-project --repository-url=https://repo.mage-os.org/ mage-os/project-community-edition .` (without a version Composer takes the newest release).

Done. See the official guide for more options (e.g. nightly builds, edge releases): [MageOS Installation](https://mage-os.org/get-started/installation/).

### Scenario C — clone an existing project from Git

You're joining a project that already has a Git repository.

```bash
make configure       # set the Magento and PHP versions to match the project
```

**Don't run `make init` yet** — first put the code in place. From the host, in the project directory:

```bash
# Important: the Magento root must be directly inside httpdocs/
git clone https://github.com/your-org/your-magento-project.git httpdocs
```

If `git clone` complains that `httpdocs/` is not empty (because of the `.gitkeep` placeholder), either delete the placeholder first (`rm httpdocs/.gitkeep`) or clone elsewhere and move the contents:

```bash
git clone https://github.com/your-org/your-magento-project.git /tmp/myrepo
mv /tmp/myrepo/* /tmp/myrepo/.[!.]* httpdocs/ 2>/dev/null
rm -rf /tmp/myrepo
```

After that, verify the layout — you should see `httpdocs/composer.json`, `httpdocs/bin/magento`, etc.

Now bring up the stack and pull dependencies:

```bash
make init
make composer-install
```

If you also have a database dump from your team:

```bash
cp /path/to/their-dump.sql.gz db_dumps/latest_dbdump.sql.gz
make import-db
```
or
```bash
cp /path/to/their-dump.sql.gz db_dumps/
make import-db FILE=db_dumps/staging-2026-04.sql.gz   # -> your filename
```

Otherwise run `make install` for a fresh DB, but make sure `app/etc/env.php` doesn't get committed to your repo (it's project-specific).

With Varnish enabled (`USE_VARNISH=yes`), `make install` connects Magento to it. A database that came from a dump keeps the settings of the place it came from, so connect it once:

```bash
bin/magento setup:config:set --no-interaction --http-cache-hosts=varnish:80
bin/magento config:set system/full_page_cache/caching_application 2
bin/magento cache:flush
```

Finally:

```bash
make sethostip
make doctor
```

`make doctor` matters most here. A dump keeps the addresses of the place it came from, and the import does not rewrite them: base URLs (the store then redirects to the live domain), the cookie domain (logins do not stick), the search host, sometimes a real SMTP server. It lists each one it finds with the command that repairs it.

You're up.

---

## Sample data

`make sample-data` adds Magento's sample catalog to an installed store: about 2,000 products with images, categories, CMS pages and blocks. `make new SAMPLE_DATA=yes` does the same at the end of a new install. It takes 5-10 minutes and can be run again without harm.

What it does beyond `bin/magento sampledata:deploy` and `setup:upgrade`:

- The media package puts the files of the six downloadable products one folder too deep, and the installer then skips those products. The files are moved to `pub/media/downloadable/files` first.
- The media gallery is synchronised, so the images of the sample CMS pages are found.
- With code from `repo.magento.com`, Magento runs this download with `var/composer_home` as Composer's home and does not see keys stored in the container's own Composer home. They are lent to that folder for the download and removed again afterwards. Keys in the project's own `auth.json` are used as they are. Code from the Mage-OS repository or mirror needs no keys.

It is meant for development stores and stops on one in production mode (`setup:upgrade` would leave it without compiled code).

## More domains (multi-store)

One Magento, several store views or websites, each on a domain of its own. The example: the default store on `shop.local`, a German store view on `de.shop.local`.

1. Create the store view in the admin: Stores > Settings > All Stores > Create Store View. Note its code (`german`). For a second website create the website, a store and a store view, and note the code of the website.

2. Tell the stack about the domain. In `.env`:

   ```bash
   EXTRA_DOMAINS=de.shop.local:german
   ```

   An entry is `domain[:code[:store|website]]`; several are separated by commas, without spaces. `b2b-shop.local:b2b:website` opens the website `b2b`. A domain without a code opens the default store.

3. Apply it:

   ```bash
   make rebuild-config && make up      # nginx, the certificate and php-fpm follow; the database is kept
   make sethostip                      # writes every domain into /etc/hosts
   ```

4. Give the store view its address in Magento:

   ```bash
   bin/magento config:set --scope=stores --scope-code=german web/unsecure/base_url https://de.shop.local/
   bin/magento config:set --scope=stores --scope-code=german web/secure/base_url https://de.shop.local/
   make cache-flush
   ```

   For a website it is `--scope=websites --scope-code=b2b`.

5. `make doctor` checks the whole chain: the code exists, the address fits, the domain resolves, the page answers, the certificate names the domain.

Without step 4 the new domain sends the visitor back to the first one: Magento takes a store's address from its base URL, not from the request.

## Composer refuses to install: security advisories

Composer 2.9 and later refuse to resolve a package version that has a known security advisory. The php-fpm image ships the current Composer 2.x, so this applies here. Every release of the matrix except MageOS 4.2.0 pins at least one such dependency, and a plain `composer create-project` ends with:

```
... found predis/predis[v2.0.0, ..., v2.4.1] but these were not loaded, because they are
affected by security advisories ("PKSA-...").
```

That is Composer doing its job, not a fault in the stack. Only fresh resolutions are affected (`create-project`, `require`, `update`). `composer install` from an existing `composer.lock` (Scenario C, `make composer-install`, `make install`) is never blocked.

State on 28 December 2026 (run `composer audit` for today's list, it grows over time):

| Release | Pinned dependencies with advisories |
|---|---|
| MageOS 4.2.0 | none |
| Magento 2.4.9, MageOS 3.x, 4.0.0, 4.1.0 | `predis/predis` |
| Magento 2.4.8-p5, MageOS 2.3.0 | `web-token/jwt-framework` |
| Magento 2.4.7-p10 | `league/flysystem`, `symfony/http-kernel`, `web-token/jwt-framework` |
| Magento 2.4.6-p15 | `laminas/laminas-diactoros`, `league/flysystem`, `spomky-labs/otphp`, `symfony/error-handler`, `symfony/http-client`, `symfony/http-kernel`, `web-token/jwt-framework` |
| Magento 2.4.6-p15 on PHP 8.1 | the seven above plus `laminas/laminas-db`, `laminas/laminas-filter`, `laminas/laminas-session` (PHP 8.1 locks older versions) |

**`make create-project` does the three steps below for you**: it resolves once without the block, asks `composer audit` which packages are affected, and writes exactly those names to `config.policy.advisories.ignore` in the new project's `composer.json`. It prints the list when it does. The rest of this section is what happens underneath, and what to do in a project that was not created that way.

To install one of these releases by hand, inside the container (`make shell`):

```bash
# 1. One-off: let this create-project through.
composer create-project --no-blocking --repository-url=https://repo.magento.com/ \
    magento/project-community-edition:2.4.9 .

# 2. See which packages are affected, and by what.
composer audit

# 3. Keep `composer require` / `composer update` working in this project:
#    ignore the advisories of the packages Magento itself pins, nothing else.
#    (Example for 2.4.9. Take the package names from step 2 or the table.)
composer config --json policy.advisories.ignore '["predis/predis"]'
```

On the older releases the list is long. Straight after `create-project`, before you add modules of your own, the flagged packages are exactly the ones Magento pins, so you can let `composer audit` write the list:

```bash
composer config --json policy.advisories.ignore "$(composer audit --locked --format=json \
    | php -r 'echo json_encode(array_keys(json_decode(stream_get_contents(STDIN), true)["advisories"] ?? []), JSON_UNESCAPED_SLASHES);')"
```

Do not repeat that later as a routine: on a project with third-party modules it would wave their advisories through as well.

Step 3 writes into the project's own `composer.json`, so it travels with the project and applies to your teammates and CI as well. `composer audit` keeps listing the ignored advisories, so they do not disappear from view.

Things to keep in mind:

- **Do not switch blocking off globally.** `policy.advisories.block: false`, `COMPOSER_NO_BLOCKING=1` in the environment or a blanket `--no-blocking` habit also let through advisories in every third-party module you add later. The scoped ignore above keeps the protection for everything else.
- **Check whether the advisory reaches you.** For `predis/predis` on 2.4.9: three advisories of low / medium severity (client options, TLS on discovered cluster nodes, `MONITOR` parsing), all fixed in Predis 3.8.2 while Magento 2.4.9 requires `^2.0`. Magento's cache layer uses the phpredis extension when it is loaded and falls back to Predis only without it (`SymfonyAdapterProvider`), and this image ships phpredis, so that code is not on the request path here. For the other packages, read the advisory (`composer audit` links it) and Adobe's security bulletins before you ship.
- **The real fix is upstream.** MageOS 4.2.0 moved to Predis 3 and needs no override. If you are free to choose, start new projects there. For Adobe releases, watch for the isolated patch or the next `-pN` that lifts the constraint, then remove the ignore.

---

That covers the typical full bootstrap. The rest of the day is `make shell`, `make cache-flush`, `make compile` and friends.

