# Metabase version migrate (Docker or JAR)

Upgrade or downgrade **Metabase** using either:

- a **Docker** image tag (`metabase/metabase:<tag>`), or
- a local **JAR** (`java -jar /path/to/metabase.jar`)

Optionally choose the application database: **H2** (default), **Postgres**, or **MySQL**.

This repo is **not** the multi-replica load-balancer stack. For Traefik + N Metabase replicas, see a separate load-balancer project.

## Requirements

- Docker Engine + Compose plugin (Docker mode, and JAR mode when using postgres/mysql)
- JDK / `java` on the host (JAR mode)

## Setup

```bash
cp .env.example .env
# Set MB_ENCRYPTION_SECRET_KEY (and DB credentials if not using H2)

./migrate-metabase.sh -h
```

## CLI

```bash
./migrate-metabase.sh docker <tag>  <mode> [--db-type h2|postgres|mysql]
./migrate-metabase.sh jar <path>    <mode> [--db-type h2|postgres|mysql]
./migrate-metabase.sh status
./migrate-metabase.sh stop
```

### Modes

| Switch | Meaning |
|--------|---------|
| `--fresh` | Backup, wipe app DB, boot target on empty schema |
| `--restore <dump>` | Backup, restore dump, boot target |
| `--upgrade-only` | Backup, keep DB (forward upgrades only) |
| `--db-type <type>` | `h2` (default) \| `postgres` \| `mysql` |
| `-h`, `--help` | Show full help |

### Examples

```bash
./migrate-metabase.sh docker v0.59.19 --fresh
./migrate-metabase.sh docker v0.59.19 --fresh --db-type postgres
./migrate-metabase.sh docker v0.55.0 --restore backups/foo.dump --db-type mysql
./migrate-metabase.sh docker v0.62.1 --upgrade-only --db-type postgres

./migrate-metabase.sh jar ~/Downloads/metabase.jar --fresh
./migrate-metabase.sh jar ~/Downloads/metabase.jar --fresh --db-type postgres
./migrate-metabase.sh jar ~/Downloads/metabase.jar --upgrade-only --db-type mysql
```

## Important

- Metabase schema migrations are **forward-only**. Downgrades need `--fresh` or `--restore` of a compatible dump.
- Use a full Docker tag (`v0.59.19`), not `v0.59`.
- **H2** cannot be shared across replicas — Docker H2 runs with `REPLICAS=1`.
- JAR serves `http://127.0.0.1:3000` by default (`MB_JAR_PORT` to override).
- JAR + postgres/mysql starts the DB container and connects via published ports (`5433` / `3307`) to avoid clashing with a local Postgres on `5432`.

## Layout

| File | Role |
|------|------|
| `migrate-metabase.sh` | Main CLI |
| `docker-compose.yml` | Traefik + Metabase + optional Postgres/MySQL profiles + H2 volume |
| `.env.example` | Config template |

## Environment overrides

`REPLICAS`, `MB_JAR_PORT`, `JAVA_BIN`, `BACKUP_DIR`, `H2_DATA_DIR`
