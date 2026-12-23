# Potion Zeitgeist

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A time clocking application for small and medium-sized businesses. Built with Elixir, Phoenix LiveView, and PostgreSQL.

## Features

- Clock in / clock out with a real-time live timer
- Times shown and entered in local time (Europe/Berlin by default), with summer and winter time
- Personal time entry history — view, edit, delete, and export
- CSV export for any user's entries
- Role-based access: `admin` and `user`
- First-run setup wizard — no manual seeding required
- Field-level AES-256-GCM encryption for personal data (GDPR-compliant)

---

## Requirements

To use Potion Zeitgeist on one Mac without installing anything else, take the [Mac app](#mac-app). For a server or a whole network, the [Docker](#docker) package is the easiest way. Running it from the source code needs:

- Elixir 1.15+
- Erlang/OTP 25+
- PostgreSQL 14+
- Node.js (for asset bundling via esbuild — installed automatically by Mix)

---

## Installation

### 1. Clone the repository

```bash
git clone <your-repo-url>
cd potion_zeitgeist
```

### 2. Install dependencies

```bash
mix deps.get
```

### 3. Configure the database

Edit `config/dev.exs` and adjust the database credentials if needed:

```elixir
config :potion_zeitgeist, PotionZeitgeist.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "potion_zeitgeist_dev"
```

### 4. Set up the database and assets

```bash
mix setup
```

This runs `ecto.create`, `ecto.migrate`, and builds the frontend assets in one step.

### 5. Start the server

```bash
mix phx.server
```

The app is now running at [http://localhost:4000](http://localhost:4000).

#### Updating a local install

After pulling new code, stop the server and run:

```bash
mix deps.get
mix ecto.migrate
mix assets.build
mix phx.server
```

`mix assets.build` rebuilds the stylesheet and JavaScript, so new pages get their icons and styles even when the asset watchers of `mix phx.server` did not pick up the change. Reload the page without the cache afterwards (Safari: Option+Command+R, Chrome on a Mac: Shift+Command+R, Windows: Ctrl+F5).

If you start the app with `MIX_ENV=prod`, run `mix assets.deploy` instead of `mix assets.build`. In production mode the server delivers the digested copy of the stylesheet that `priv/static/cache_manifest.json` names, and only `mix assets.deploy` writes a new one; restart the server afterwards.

When the stylesheet a page is loaded with lacks icons that the pages use, the app shows a red note at the bottom of the page with these steps. The icons are then invisible, and buttons with an icon look as if their text were pushed to the right. The note only looks at icons: an outdated stylesheet can also miss other styles of a new page without any new icon, so rebuild it after every update.

### 6. Create the administrator account

On first launch, visiting any page will redirect you to **`/setup`**, where you create the initial administrator account. This page is only shown once — it becomes inaccessible as soon as an admin exists.

### Time zone

Clock-in and clock-out times are stored in UTC. The app shows them, and reads times typed into the edit forms, in one time zone for everyone, with summer and winter time: `Europe/Berlin` unless the environment variable `TIME_ZONE` names another one (an IANA name of the form Area/City such as `Europe/Vienna` or `Europe/Zurich`; short names such as `CET` are refused, since the database would read them without summer time). Days and months begin at midnight in that zone, for the dashboard's total of today, the daily totals in the CSV export and the month of an invoice. Durations are the real time worked, so a night shift across the change to winter time counts the extra hour.

- `mix phx.server`: `TIME_ZONE=Europe/Vienna mix phx.server` (only needed for a zone other than Europe/Berlin).
- Docker: `TIME_ZONE=Europe/Vienna` in `.env`, then `docker compose up -d`.

Changing the zone later only changes how the stored times are shown. The app does not start with a name it does not know, and says so in its log.

When summer time ends, the hour from 2:00 to 3:00 happens twice. In the edit form a time the form already showed is kept as it was. A changed time in that hour stays on the side of the change the field was on (summer or winter time), as long as the clock-in stays before the clock-out; otherwise it is the first of the two (still summer time). A time in the hour that is skipped when summer time begins (2:00 to 3:00 in Germany) is refused.

---

## Development

Start an interactive server session:

```bash
iex -S mix phx.server
```

Reset the database (drops and recreates everything):

```bash
mix ecto.reset
```

---

## Production Deployment

### Required environment variables

| Variable | Description |
|---|---|
| `DATABASE_URL` | PostgreSQL connection string, e.g. `ecto://user:pass@host/db` |
| `SECRET_KEY_BASE` | Phoenix secret key — generate with `mix phx.gen.secret` |
| `VAULT_KEY` | 32-byte AES encryption key encoded as Base64 (see below) |
| `PHX_HOST` | Host names people use to open the app, comma-separated, e.g. `example.com` (default `localhost`) |
| `FORCE_SSL` | Redirects HTTP to HTTPS and sends HSTS (default `true`; the reverse proxy must set `X-Forwarded-Proto`). `false` serves plain HTTP. The Docker image defaults to `false`. |
| `TIME_ZONE` | Optional. Time zone of the times shown and typed in the app, see [Time zone](#time-zone) (default `Europe/Berlin`) |
| `BIND_IP` | Optional. IP address the server listens on (default: all addresses). `127.0.0.1` makes the app reachable only from the same computer. |
| `DATABASE_SOCKET_DIR` | Optional. Folder of PostgreSQL's Unix socket; the app then connects through the socket instead of TCP. |

### Generate a vault key

Run this once and store the result securely (e.g. in your secrets manager):

```bash
iex -e ':crypto.strong_rand_bytes(32) |> Base.encode64() |> IO.puts()'
```

Set the output as `VAULT_KEY` in your production environment. **Never use the development key in production.**

> **Important:** The `VAULT_KEY` encrypts all personal data in the database. Losing this key makes encrypted data permanently unrecoverable. Back it up securely.

### Build and migrate

```bash
PHX_SERVER=true mix phx.server
```

Or using a release:

```bash
mix release
DATABASE_URL=... SECRET_KEY_BASE=... VAULT_KEY=... PHX_HOST=... bin/potion_zeitgeist start
```

See the [Phoenix deployment guide](https://hexdocs.pm/phoenix/deployment.html) for full instructions including reverse proxy setup.

---

## Docker

The Docker package brings everything the app needs: the app itself and its own PostgreSQL 16 database, started together by `docker-compose.yml`. You only need [Docker](https://docs.docker.com/get-docker/) (Docker Desktop on Windows and macOS), no Elixir, Node.js or PostgreSQL.

- **Your data survives updates.** It lives in two named Docker volumes, not in the containers: `potion_zeitgeist_postgres_data` (the database) and `potion_zeitgeist_app_data` (the keys). Updating, restarting or recreating the containers never touches them.
- **Database changes are applied automatically.** On every start the app waits for the database, checks the encryption key and runs any pending migrations. Migrations extend the database; they don't reset it.
- **Keys are generated on the first start** and kept in the app's volume, unless you set them yourself in `.env`.
- Images are published for Intel/AMD and ARM (including Apple Silicon) as [`ghcr.io/siggijava/potion_zeitgeist`](https://github.com/SiggiJava/potion_zeitgeist/pkgs/container/potion_zeitgeist).

### Install

1. Create a folder, e.g. `potion_zeitgeist`, and save [`docker-compose.yml`](https://raw.githubusercontent.com/SiggiJava/potion_zeitgeist/main/docker-compose.yml) in it. Optionally save [`.env.example`](https://raw.githubusercontent.com/SiggiJava/potion_zeitgeist/main/.env.example) there as `.env` to change settings (see below).
2. Open a terminal in that folder and start the app:

   ```bash
   docker compose up -d
   ```

3. Open [http://localhost:4000](http://localhost:4000). On the first visit you are taken to `/setup`, where you create the administrator account.
4. **Back up the keys right away** and keep the copy somewhere safe (not only on this computer):

   ```bash
   docker compose cp app:/app/data/secrets.env ./secrets.env.backup
   ```

   `VAULT_KEY` in that file encrypts the names and e-mail addresses in the database. A database backup is useless without it.

### Settings

Settings go into a file named `.env` next to `docker-compose.yml` (all optional, see `.env.example`). After changing it, run `docker compose up -d` again.

| Variable | Default | Meaning |
|---|---|---|
| `PHX_HOST` | `localhost` | Host names or IP addresses used to open the app, separated by commas, e.g. `zeit.example.com,192.168.1.20`. The live pages (clocking in, dialogs, buttons) only work from these hosts and from localhost. |
| `APP_PORT` | `4000` | Port on the computer running Docker. |
| `FORCE_SSL` | `false` | `true` when the app is served over HTTPS by a reverse proxy: plain HTTP is then redirected to HTTPS and browsers are told to stay on HTTPS (HSTS). |
| `TIME_ZONE` | `Europe/Berlin` | Time zone of the times shown and typed in the app, see [Time zone](#time-zone). |
| `APP_VERSION` | `latest` | Image version: `latest`, a release such as `1.2.0`, or `sha-<commit>`. |
| `SECRET_KEY_BASE`, `VAULT_KEY` | generated | Set them only if you want to manage the keys yourself. Never change `VAULT_KEY` of an existing installation. |
| `POSTGRES_PASSWORD` | `postgres` | Database password. Only used when the database volume is created for the first time; letters and digits only. The database port is not published on the computer. |
| `COMPOSE_PROJECT_NAME` | `potion_zeitgeist` | Only for a second, separate installation on the same computer (it then gets its own containers and volumes). |

**Using the app from other computers in your network:** open it with the address of the computer running Docker, e.g. `http://192.168.1.20:4000`, and put that address into `PHX_HOST` (e.g. `PHX_HOST=192.168.1.20`). Without it the pages load, but the live parts don't react.

**HTTPS:** put a reverse proxy (e.g. Caddy, Traefik, nginx) in front of port 4000, set `PHX_HOST=your.domain` and `FORCE_SSL=true`. The proxy must forward the original `Host` header and `X-Forwarded-Proto` (nginx: `proxy_set_header Host $host;` and `proxy_set_header X-Forwarded-Proto $scheme;`) and pass WebSocket connections on `/live`.

### Update

```bash
docker compose pull
docker compose up -d
```

`pull` downloads the new image, `up -d` replaces the app container and leaves the database container and both volumes alone. The new version applies its database migrations by itself when it starts. Watch it with `docker compose logs -f app`.

Making a backup first (see below) is a good habit. To stay on a version, set `APP_VERSION` in `.env`.

### What keeps and what deletes your data

| Command | Data |
|---|---|
| `docker compose up -d`, `restart`, `stop`, `down`, `pull` | kept |
| Moving or renaming the folder with `docker-compose.yml` | kept (the project name `potion_zeitgeist` is fixed in the file) |
| `docker compose down -v`, `docker volume rm …`, `docker system prune --volumes` | **deleted** |

Every folder with this `docker-compose.yml` controls the same installation, also a copy. To try something in a second, separate installation, set `COMPOSE_PROJECT_NAME` (and another `APP_PORT`) in that folder's `.env`; otherwise `docker compose down -v` there deletes the real data.

The app keeps running with PostgreSQL 16. Don't change `postgres:16-alpine` in `docker-compose.yml` to a newer major version: it can't open the existing database. A major upgrade is a backup, a new volume and a restore.

### Backup and restore

Backup (database dump plus keys), written to the current folder. Keep both files together, and somewhere else than this computer:

```bash
docker compose exec -T db pg_dump -U postgres -Fc -f /tmp/backup.dump potion_zeitgeist_prod
docker compose cp db:/tmp/backup.dump ./backup.dump
docker compose cp app:/app/data/secrets.env ./secrets.env.backup
```

`secrets.env` always holds the keys in use, also when they are set in `.env`.

Restore, into the existing installation or on a new computer (with `docker-compose.yml`, `backup.dump` and `secrets.env.backup` in the folder). This replaces the database with the backup:

```bash
# 1. The keys: add the lines of the key backup to .env
#    (if .env already has SECRET_KEY_BASE= or VAULT_KEY= lines, remove them first)
cat secrets.env.backup >> .env
# 2. Stop the app, replace the database with the backup
docker compose up -d --wait db
docker compose stop app
docker compose exec -T db dropdb -U postgres --if-exists --force potion_zeitgeist_prod
docker compose exec -T db createdb -U postgres potion_zeitgeist_prod
docker compose cp ./backup.dump db:/tmp/backup.dump
docker compose exec -T db pg_restore -U postgres -d potion_zeitgeist_prod --exit-on-error /tmp/backup.dump
# 3. Start the app; a backup from an older version is migrated forward
docker compose up -d
```

On Windows, use `type secrets.env.backup >> .env` in the Command Prompt or copy the lines with an editor. CI runs these exact commands on every change (`.github/scripts/docker-smoke-test.sh`).

### Build the image from the source code

In a clone of this repository, Docker Compose also reads `docker-compose.override.yml`, which builds the app image from the source instead of downloading it:

```bash
git pull
docker compose up -d --build
```

The database and volumes are the same as with the published image. The build compiles the stylesheet and JavaScript into the image, so no separate asset rebuild is needed.

### Coming from the earlier Docker setup

- Keys you already have in `.env` (`SECRET_KEY_BASE`, `VAULT_KEY`) keep being used, and are also recorded in the app's volume from now on.
- The database volume is now always called `potion_zeitgeist_postgres_data`. That is the name the earlier setup used when the folder was called `potion_zeitgeist`. If your folder had another name, `docker volume ls` shows the old volume as `<name>_postgres_data` (`<name>` is the folder name in lower case): put `COMPOSE_PROJECT_NAME=<name>` into `.env` to keep using it.
- The earlier image always redirected to HTTPS. If you open the app over HTTPS through a reverse proxy, set `FORCE_SSL=true` and `PHX_HOST=<your domain>` in `.env`; the new default is plain HTTP.

### Troubleshooting

- **The setup page appears although you had data:** the app is looking at an empty database volume, e.g. after `docker compose down -v` or with another volume name. Check `docker volume ls`.
- **Buttons or live pages don't react when the app is opened by IP or host name:** add that address to `PHX_HOST`.
- **The app does not start and the log says "VAULT_KEY does not match the data in the database":** the key is not the one the data was encrypted with. Put the original key back (from `secrets.env.backup` into `.env`). The data has not been changed.
- See what the app does: `docker compose logs -f app`.

### Manual migration and rollback

Migrations run automatically on start. To run them by hand, or to roll back to a version:

```bash
docker compose exec app bin/potion_zeitgeist eval "PotionZeitgeist.Release.migrate()"
docker compose exec app bin/potion_zeitgeist eval "PotionZeitgeist.Release.rollback(PotionZeitgeist.Repo, <version>)"
```

### Publishing images (maintainers)

The CI workflow builds and tests the image for both platforms on every pull request. After a push to `main` it publishes `latest` and `sha-<commit>`, after a tag `v1.2.3` the tags `1.2.3`, `1.2` and `1`. A copy on Docker Hub is published as well when the repository variable `DOCKERHUB_USERNAME` and the secret `DOCKERHUB_TOKEN` are set.

GitHub creates the package as private on the first publish. Make it public once (your GitHub profile → Packages → potion_zeitgeist → Package settings → Change visibility → Public), so other installations can download it without logging in. CI shows a warning until then.

---

## Mac app

For one Mac, without a terminal and without Docker: **Potion Zeitgeist.app** brings the app and its own PostgreSQL 16 database. Double-click it and the app opens in the browser. It needs macOS 15 (Sequoia) or newer, on Apple silicon or Intel. Download: [Potion-Zeitgeist-Mac.zip](https://github.com/SiggiJava/potion_zeitgeist/releases/download/mac-app/Potion-Zeitgeist-Mac.zip); step-by-step instructions in German and English are on the [release page](https://github.com/SiggiJava/potion_zeitgeist/releases/tag/mac-app).

What it does:

- **Start:** a small window shows progress while the app starts the database and the server, then http://localhost:4747 opens in the browser (the next free port if another program uses 4747). On the first visit you create the administrator account. A click on the Dock icon opens the browser again.
- **Only this Mac:** the server listens on 127.0.0.1 only, and the database has no network port at all (a Unix socket in a private folder).
- **Quitting** the app (Dock, menu, logging out) stops the server and the database properly. Leftovers of a crashed app are stopped on the next start.
- **Data:** `~/Library/Application Support/Potion Zeitgeist/` holds the database (`postgres/`) and the generated keys (`secrets.env`, as in the Docker package). Logs are in `~/Library/Logs/Potion Zeitgeist/`.
- **Backups** (`potion_zeitgeist.dump` and `secrets.env`) go to `~/Library/Application Support/Potion Zeitgeist/Backups/<date>/`: weekly, before every new version and from the menu (*Create Backup*, *Show Backups*). *Restore Backup …* takes such a folder or a backup of the Docker package (`backup.dump` and `secrets.env.backup` in one folder). It saves the current data first, restores into a new database, checks the backup's keys against it and only then replaces the data.
- **Updates:** replace the app with the new download; the data stays, and the first start of a new version backs it up first.
- Texts in German on a Mac set to German, otherwise in English.

**Unsigned app:** the app is only signed ad hoc, not with an Apple Developer ID, and not notarized. macOS therefore blocks the first start; allow it once under System Settings › Privacy & Security › Open Anyway. Signing and notarizing would need an Apple Developer Program membership.

**Uninstall:** quit the app and move it to the Bin. To delete the data too, delete `~/Library/Application Support/Potion Zeitgeist` (it holds the backups as well) and `~/Library/Logs/Potion Zeitgeist`.

### Building the Mac app (maintainers)

The sources are in `macos/`:

- `build-runtime.sh` builds the runtime for the architecture of the Mac it runs on: the release of the app with Erlang/OTP (prebuilt by [erlef/otp_builds](https://github.com/erlef/otp_builds)) and Elixir in the versions of the `Dockerfile`, and PostgreSQL 16 built from source by `build-postgres.sh`. `runtime_tool.py` makes PostgreSQL relocatable and signs and checks the programs (architectures, macOS 15.0 as the minimum, no libraries from outside).
- `build-app.sh` joins the runtimes of Apple silicon and Intel into one universal runtime, compiles the launcher (`build-launcher.sh`; Swift and AppKit, sources in `app/Sources/`), signs everything ad hoc and builds `dist/Potion Zeitgeist.app` and `dist/Potion-Zeitgeist-Mac.zip`.
- The launcher copies the runtime out of the app into the data folder once per build (so the quarantine flag of a download and App Translocation don't matter), starts PostgreSQL on a Unix socket, runs `PotionZeitgeist.Release.create_database/0` and `setup/0`, then starts the release with `BIND_IP=127.0.0.1`, `FORCE_SSL=false`, `DATABASE_SOCKET_DIR` and `RELEASE_DISTRIBUTION=none`.
- With `PZ_SELFTEST=<file>` the app opens no browser and writes what it does into that file. `PZ_HOME`, `PZ_LOG_DIR`, `PZ_BACKUP_DIR`, `PZ_SOCKET_DIR` and `PZ_LANG` (`de` or `en`) change its folders and language.

CI (`.github/workflows/ci.yml`) builds the runtime on an Apple silicon and an Intel runner, builds the app and runs `.github/scripts/mac-app-test.sh` with it on both (setup, login, quitting, backups, restores, a crashed app, a busy port, an update). The zip is attached to every run as an artifact. After a push to `main` the tested app replaces the download in the release `mac-app`.

---

## License

[MIT](LICENSE) — Copyright (c) 2026 Michael Piegza
