# matomo-fast-fixes

Matomo Docker image based on [crazy-max/docker-matomo](https://github.com/crazy-max/docker-matomo)
(same runtime: Alpine, nginx, PHP-FPM, s6-overlay, cron sidecar, same environment
variables), but rebuilt automatically:

- **new Matomo release** of the tracked major line: built, tested and published
  within ~3 hours, deployed on the servers within 24 hours,
- **security patches** of everything inside the image (Alpine packages: PHP,
  nginx, OpenSSL, musl, ...): fresh rebuild every night, published only when a
  package actually changed,
- **other services** of the stack (MariaDB, Redis, msmtpd, geoip-updater) use
  tags of supported release lines and are pulled by the server update script.

Image: `ghcr.io/hlidacstatu/matomo` with tags `6.0.1`, `6.0`, `6`, `latest`
and an immutable `6.0.1-<date>.<run>` per build. Servers track `:6`.

**Supported version: Matomo 6** (needs MariaDB 10.6+ or MySQL 8.0+). Matomo 5
is no longer built; the upgrade from 5 is tested in CI on an installed Matomo
with data, see
[Upgrading to a new Matomo major version](#upgrading-to-a-new-matomo-major-version).

## How it works

```
GitHub Actions                                   Server (systemd timer, 2x a day)
--------------                                   --------------------------------
release-check   every 3 h                        matomo-update.sh
  git ls-remote matomo-org/matomo                  docker compose pull
  newer 6.x.y + tarball + signature?               nothing new -> exit
  -> bump build.config on a branch                 backup: DB dump + /data/config
  -> build-publish (always)                        stop cron, up --wait, verify
  -> fast-forward main                             (HTTP, version, core:update)
                                                   start cron
security-rebuild   daily, no cache                 failure -> re-tag old images,
  -> build-publish (if content changed)              restore DB + config, block
                                                     the failed image ID
ci   push / PR
  shellcheck, bats, integration test
  -> build-publish (if-changed / never)

build-publish
  build candidate -> smoke test -> Trivy report -> fingerprint
  -> compare with published image -> push -> verify -> prune old versions
```

- The Matomo tarball is verified against the release signing key committed in
  `keys/` (fingerprint asserted in `build.config`).
- "Changed" is decided by a content fingerprint (installed package versions,
  Matomo version, gosu, rootfs files), not by image digests, which change on
  every rebuild.
- Pre-releases (`-rc`, `-b`, nightlies) and new major versions are never picked
  up automatically. A new major is announced as a workflow warning; switching
  is a manual change of `MATOMO_MAJOR`, `MATOMO_VERSION` and
  `MATOMO_UPGRADE_FROM_VERSION` in `build.config` and of `MATOMO_IMAGE` on the
  servers. CI upgrades an installed Matomo of the previous major with data to
  the candidate, including a rollback (`test/integration/major-upgrade.sh`).
- Trivy findings are reported in the job summary but do not block publishing.

All build settings live in [`build.config`](build.config). Cron schedules are in
the workflow files because GitHub cannot read them from elsewhere.

## Server installation

Requirements: Docker Engine 25+ with the compose plugin (healthcheck
`start_interval`), `jq`, `flock` (util-linux), `curl`, `gzip`.

The repository and the image are public: no token or `docker login` is
needed on the servers.

1. **Scripts.**

   ```sh
   git clone https://github.com/HlidacStatu/matomo-fast-fixes /opt/matomo-fast-fixes
   ```

2. **Stack.** Put `server/compose.yml` into the stack directory (e.g.
   `/opt/matomo`) and create the configuration from the examples:

   ```sh
   cd /opt/matomo
   cp /opt/matomo-fast-fixes/server/compose.yml .
   cp /opt/matomo-fast-fixes/server/.env.example .env
   cp /opt/matomo-fast-fixes/server/matomo.env.example matomo.env
   cp /opt/matomo-fast-fixes/server/msmtpd.env.example msmtpd.env
   cp /opt/matomo-fast-fixes/server/geoip-updater.env.example geoip-updater.env
   chmod 600 .env msmtpd.env geoip-updater.env
   ```

   **Migrating a running crazymax stack:** do not do this by hand, run
   `server/migrate-from-crazymax.sh OLD_DIR NEW_DIR` instead. It generates
   this configuration from the running containers, keeps the data in place,
   moves the old files to `OLD_DIR/_old_`, rolls back automatically on
   failure and installs the timer from step 3. The switch keeps all software
   versions when this repository publishes an image of the running Matomo
   version (database untouched); otherwise it upgrades Matomo during the
   switch, including database migrations. The timer upgrades afterwards.
   Downtime is
   the recreation of the containers plus Matomo's start (31 s in the CI
   test with a fresh Matomo; longer with a large installed one). After the
   migration, deploy with `systemctl start matomo-update.service`, not with
   a plain `docker compose up -d` (that would pull and recreate without a
   backup).
   Details and the manual procedure are in [MIGRATION.md](MIGRATION.md).

3. **Update script.**

   ```sh
   /opt/matomo-fast-fixes/server/install-timer.sh /opt/matomo /data/matomo/backups http://127.0.0.1:8000/matomo.php 2400
   ```

   Arguments: `COMPOSE_DIR BACKUP_DIR HEALTH_URL WAIT_TIMEOUT_SECONDS`. This
   writes `/etc/matomo-update/matomo-update.env` from the example (an
   existing file must point to the same `COMPOSE_DIR`; it gets the four
   given values and keeps its other values), installs the
   systemd units with the real path of this checkout and enables the timer.

   First run by hand: `systemctl start matomo-update.service && journalctl -u matomo-update -n 50`.

### Update script behaviour

`server/matomo-update.sh CONFIG_FILE` - see the header of the script for details.

| Situation | Result | Exit |
|---|---|---|
| no new image | nothing happens (no restart, no backup) | 0 |
| new image, verification passes | deployed, old backups/images pruned | 0 |
| new image, verification fails or run interrupted | rolled back to the previous images, config restored, DB restored if the Matomo version or the schema changed, image ID blocked | 1 |
| rollback fails | log event `rollback_failed`, backups kept for manual restore | 1 |
| invalid config / missing tools / database too old for the new Matomo | nothing happens | 2 |

Logs are JSON lines in journald and in `LOG_FILE`, e.g.
`jq 'select(.level != "info")' /var/log/matomo-update/matomo-update.log`.

A rollback restores the database dump when the failed update changed the
Matomo version (its migrations may have changed data, or stopped before they
touched the schema) or the schema fingerprint (tables, columns, indexes,
recorded schema versions; see `server/lib/db.sh`). A rebuild of the same
Matomo version (security patches) that fails keeps the live data. Only a
restore discards the tracking data written since the dump snapshot: during
the dump itself (Matomo keeps tracking meanwhile; minutes to tens of minutes
on a large database) and until the rollback.
The systemd unit gives a rollback `TimeoutStopSec` to finish when the run
is stopped or times out, and the script ignores further signals meanwhile.
MariaDB is tracked on its `major.minor` line, so the timer only applies
patch releases. Changing that line (e.g. to a newer LTS) is a manual
maintenance step: a rollback cannot start an older MariaDB on a data
directory that a newer minor version has upgraded. Before a dump the script checks that the backup
filesystem has at least as much free space as the database. Containers are
always started with `up --pull never`, so a rollback is not undone by a pull
of a `latest` tag. Blocked images are listed in
`$STATE_DIR/blocked-images`; delete a line to allow a retry of that image.

### Upgrading to a new Matomo major version

Only one major line is built. The images of the previous one (`:5`) stay in
GHCR at the last release without further security rebuilds, and the retention
(`KEEP_PACKAGE_VERSIONS`) eventually deletes them; `docker compose pull`, and
with it every update of the stack, fails then. Upgrade the servers soon.

Before Matomo 5 -> 6 check:

- **MariaDB 10.6 or newer** (MySQL 8.0). The update script reads the minimum
  from the new image and refuses an older database with exit code 2 before
  anything changes (`database_unsupported`). `MARIADB_IMAGE` and
  `MATOMO_IMAGE` can be raised together, but separate steps are safer: a
  rollback cannot undo a MariaDB upgrade.
- **Plugins in `MATOMO_WEB_DIR/plugins`**: Matomo does not load a plugin that
  does not declare support for 6. Update them afterwards in the Marketplace.
- **`[General] proxy_host_headers`** in `config.ini.php`: `trusted_hosts` must
  contain both the public hostname and the one used to reach Matomo, otherwise
  the login form is replaced by a warning.
- **`TrackingSpamPrevention`** becomes active and by default ignores headless
  browsers and traffic from cloud providers, so visit counts may drop (Administration ->
  General settings).

Then set the new line in the stack's `.env` and start the update (backup,
`core:update`, verification and automatic rollback as for any update):

```sh
cd /opt/matomo-fast-fixes && git pull
# in the stack directory: MATOMO_IMAGE=ghcr.io/hlidacstatu/matomo:6
systemctl start matomo-update.service && journalctl -u matomo-update -n 50
```

Matomo is down while it migrates the database. After a rollback `.env` still
says `:6`, but the containers run the previous version and the failed image is
skipped until a newer one is published.

**Manual rollback** to a specific build: set `MATOMO_IMAGE` in `.env` to an
immutable tag (e.g. `ghcr.io/hlidacstatu/matomo:6.0.1-20261230.123.1`),
restore the matching backup from `BACKUP_DIR` if the DB was migrated, then
`docker compose up -d`.

## Maintenance

- **Upstream changes** (crazymax): `Dockerfile` and `rootfs/` are taken from
  upstream with the modifications listed at the top of the `Dockerfile`.
  Review upstream changes when moving to a new Alpine branch (PHP package
  names change, e.g. `php85`).
- **New Alpine branch**: change `ALPINE_VERSION` (and PHP package names if
  needed) in a pull request; CI builds and tests it.
- **GitHub Actions** are pinned by SHA; Dependabot proposes updates.
- **Build time**: one platform (`linux/amd64`) keeps the daily rebuild short;
  each extra platform in `PLATFORMS` is built under QEMU. `KEEP_PACKAGE_VERSIONS`
  limits the number of image versions kept in GHCR.

## Tests

- `bats test/unit` - unit tests of the scripts,
- `test/smoke/run.sh IMAGE VERSION TIMEOUT` - smoke test of an image,
- `test/integration/run.sh IMAGE` - full update, rollback and block cycle of
  `matomo-update.sh` against a local registry (needs Docker; runs in CI),
- `sudo test/migration/run.sh IMAGE` - migration of a real crazymax stack:
  dry run, automatic rollback, successful migration, timer installation and
  first update run (needs Docker and systemd; runs in CI).
