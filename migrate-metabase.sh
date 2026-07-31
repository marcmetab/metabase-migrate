#!/usr/bin/env bash
#
# Upgrade / downgrade Metabase for either:
#   • Docker image tags (scaled replicas behind Traefik), or
#   • a local Metabase JAR (java -jar)
#
# Also selects the application database backend:
#   h2 (default) | postgres | mysql
#
# Metabase does NOT support in-place schema downgrades — Liquibase only goes
# forward — so rolling to an older version needs --fresh or --restore of a
# dump taken on that older version (or earlier).
#
# Usage (Docker):
#   ./migrate-metabase.sh docker v0.59.19 --fresh
#   ./migrate-metabase.sh docker v0.59.19 --fresh --db-type postgres
#   ./migrate-metabase.sh docker v0.55.0 --restore backups/foo.dump --db-type mysql
#   ./migrate-metabase.sh docker v0.62.1 --upgrade-only --db-type postgres
#
# Usage (JAR — pass the path to the desired metabase.jar):
#   ./migrate-metabase.sh jar /path/to/metabase.jar --fresh
#   ./migrate-metabase.sh jar /path/to/metabase.jar --fresh --db-type postgres
#   ./migrate-metabase.sh jar /path/to/metabase.jar --upgrade-only --db-type mysql
#   ./migrate-metabase.sh jar /path/to/metabase.jar --restore backups/foo.dump
#
# Other:
#   ./migrate-metabase.sh status
#   ./migrate-metabase.sh stop          # stop JAR process and/or Docker metabase
#
# Optional env:
#   REPLICAS=3          Docker replicas (forced to 1 for H2)
#   MB_JAR_PORT=3000    Host port for JAR mode
#   JAVA_BIN=java       Java executable
#
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPLICAS="${REPLICAS:-3}"
BACKUP_DIR="${BACKUP_DIR:-./backups}"
RUN_DIR="${RUN_DIR:-./run}"
LOG_DIR="${LOG_DIR:-./logs}"
JAR_PID_FILE="${RUN_DIR}/metabase-jar.pid"
JAR_LOG_FILE="${LOG_DIR}/metabase-jar.log"
MB_JAR_PORT="${MB_JAR_PORT:-3000}"
JAVA_BIN="${JAVA_BIN:-java}"
H2_DATA_DIR="${H2_DATA_DIR:-./h2-data}"

die() { echo "Error: $*" >&2; exit 1; }
need_cmd() { command -v "$1" &>/dev/null || die "'$1' is required"; }

# Portable in-place sed for GNU + BSD/macOS.
sedi() { sed -i.bak "$1" .env && rm -f .env.bak; }

ensure_env_file() {
  if [[ ! -f .env ]]; then
    [[ -f .env.example ]] || die "No .env or .env.example found"
    echo "No .env found — copying .env.example (edit secrets before production use)."
    cp .env.example .env
  fi
}

env_val() {
  # shellcheck disable=SC1091
  set -a; source .env; set +a
  local v="${!1-}"
  v="${v%\"}"; v="${v#\"}"
  v="${v%\'}"; v="${v#\'}"
  printf '%s' "$v"
}

set_env_kv() {
  local key="$1" val="$2"
  if grep -qE "^${key}=" .env; then
    # Escape & \ for sed replacement.
    local esc="${val//\\/\\\\}"
    esc="${esc//&/\\&}"
    sedi "s|^${key}=.*|${key}=${esc}|"
  else
    printf '%s=%s\n' "$key" "$val" >> .env
  fi
}

normalize_db_type() {
  local t="${1:-h2}"
  case "$t" in
    h2|H2) echo h2 ;;
    postgres|postgresql|POSTGRES|POSTGRESQL) echo postgres ;;
    mysql|MYSQL|mariadb|MARIADB) echo mysql ;;
    *) die "Unknown --db-type '$t' (use h2, postgres, or mysql)" ;;
  esac
}

compose_profile_for() {
  case "$1" in
    postgres) echo db-postgres ;;
    mysql) echo db-mysql ;;
    h2) echo "" ;;
  esac
}

db_container_host() {
  case "$1" in
    postgres) echo postgres ;;
    mysql) echo mysql ;;
    h2) echo "" ;;
  esac
}

db_container_port() {
  case "$1" in
    postgres) echo 5432 ;;
    mysql) echo 3306 ;;
    h2) echo "" ;;
  esac
}

db_host_port_default() {
  case "$1" in
    postgres) echo 5433 ;;
    mysql) echo 3307 ;;
    h2) echo "" ;;
  esac
}

apply_db_type_env() {
  local db_type="$1" runtime="$2"
  local host port host_port
  host="$(db_container_host "$db_type")"
  port="$(db_container_port "$db_type")"
  host_port="$(db_host_port_default "$db_type")"

  set_env_kv MB_DB_TYPE "$db_type"
  set_env_kv MB_DB_FILE /metabase-data/metabase

  if [[ "$db_type" == h2 ]]; then
    set_env_kv MB_DB_HOST ""
    set_env_kv MB_DB_PORT ""
    return
  fi

  if [[ "$runtime" == jar ]]; then
    # JAR on the host talks to published Compose ports.
    set_env_kv MB_DB_HOST 127.0.0.1
    set_env_kv MB_DB_PORT "$host_port"
    set_env_kv MB_DB_HOST_PORT "$host_port"
  else
    set_env_kv MB_DB_HOST "$host"
    set_env_kv MB_DB_PORT "$port"
    set_env_kv MB_DB_HOST_PORT "$host_port"
  fi
}

compose_cmd() {
  local profile
  profile="$(compose_profile_for "$(env_val MB_DB_TYPE)")"
  if [[ -n "$profile" ]]; then
    COMPOSE_PROFILES="$profile" docker compose "$@"
  else
    # Explicitly clear profiles so a leftover COMPOSE_PROFILES in the
    # environment does not bring up postgres/mysql during an H2 run.
    COMPOSE_PROFILES="" docker compose "$@"
  fi
}

need_docker() {
  need_cmd docker
  docker compose version &>/dev/null || die "docker compose plugin is required"
}

start_db_backend() {
  local db_type="$1"
  need_docker
  case "$db_type" in
    postgres)
      echo "Starting Postgres (profile db-postgres)..."
      COMPOSE_PROFILES=db-postgres docker compose up -d postgres
      wait_service_healthy postgres
      ;;
    mysql)
      echo "Starting MySQL (profile db-mysql)..."
      COMPOSE_PROFILES=db-mysql docker compose up -d mysql
      wait_service_healthy mysql
      ;;
    h2)
      echo "Using embedded H2 (no external DB container)."
      ;;
  esac
}

wait_service_healthy() {
  local svc="$1" i=0
  echo "Waiting for ${svc} to become healthy..."
  while (( i < 60 )); do
    local st
    st="$(docker compose ps "$svc" --format '{{.Status}}' 2>/dev/null || true)"
    if grep -q '(healthy)' <<<"$st"; then
      echo "${svc} is healthy."
      return 0
    fi
    sleep 3
    ((++i))
  done
  die "${svc} did not become healthy — see: docker compose logs ${svc}"
}

backup_db() {
  mkdir -p "$BACKUP_DIR"
  local stamp out db_type
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  db_type="$(env_val MB_DB_TYPE)"
  db_type="$(normalize_db_type "${db_type:-h2}")"

  case "$db_type" in
    postgres)
      out="${BACKUP_DIR}/metabase-postgres-${stamp}.dump"
      echo "Backing up Postgres -> ${out}"
      compose_cmd exec -T postgres \
        pg_dump -U "$(env_val MB_DB_USER)" -d "$(env_val MB_DB_NAME)" -Fc \
        > "$out"
      ;;
    mysql)
      out="${BACKUP_DIR}/metabase-mysql-${stamp}.sql"
      echo "Backing up MySQL -> ${out}"
      compose_cmd exec -T mysql \
        mysqldump -u"$(env_val MB_DB_USER)" -p"$(env_val MB_DB_PASS)" \
        --single-transaction --databases "$(env_val MB_DB_NAME)" \
        > "$out"
      ;;
    h2)
      out="${BACKUP_DIR}/metabase-h2-${stamp}.tgz"
      echo "Backing up H2 data -> ${out}"
      stop_jar_quiet || true
      compose_cmd stop metabase >/dev/null 2>&1 || true
      mkdir -p "$H2_DATA_DIR"
      local vol
      vol="$(h2_docker_volume_name)"
      if [[ -n "$vol" ]]; then
        docker run --rm \
          -v "${vol}:/data:ro" \
          -v "$(pwd)/${BACKUP_DIR}:/backup" \
          alpine tar czf "/backup/$(basename "$out")" -C /data .
      fi
      if [[ -d "$H2_DATA_DIR" ]] && compgen -G "${H2_DATA_DIR}/*" >/dev/null; then
        tar czf "${out%.tgz}-jar.tgz" -C "$H2_DATA_DIR" .
        echo "  Also wrote ${out%.tgz}-jar.tgz (JAR H2 dir)"
      fi
      [[ -f "$out" ]] || out="${out%.tgz}-jar.tgz"
      [[ -f "$out" ]] || { echo "  (no H2 files found yet — empty backup skipped)"; out=""; }
      ;;
  esac

  if [[ -n "${out}" && -f "$out" ]]; then
    echo "  Backup size: $(du -h "$out" | awk '{print $1}')"
    printf '%s\n' "$out"
  else
    printf '\n'
  fi
}

wipe_app_db() {
  local db_type user db
  db_type="$(normalize_db_type "$(env_val MB_DB_TYPE)")"
  user="$(env_val MB_DB_USER)"
  db="$(env_val MB_DB_NAME)"

  case "$db_type" in
    postgres)
      echo "Wiping Postgres database '${db}'..."
      compose_cmd exec -T postgres psql -U "$user" -d postgres -v ON_ERROR_STOP=1 <<SQL
SELECT pg_terminate_backend(pid)
  FROM pg_stat_activity
 WHERE datname = '${db}' AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS "${db}";
CREATE DATABASE "${db}" OWNER "${user}";
SQL
      ;;
    mysql)
      echo "Wiping MySQL database '${db}'..."
      compose_cmd exec -T mysql \
        mysql -u"$user" -p"$(env_val MB_DB_PASS)" -e \
        "DROP DATABASE IF EXISTS \`${db}\`; CREATE DATABASE \`${db}\`;"
      ;;
    h2)
      echo "Wiping H2 data..."
      stop_jar_quiet || true
      compose_cmd stop metabase >/dev/null 2>&1 || true
      mkdir -p "$H2_DATA_DIR"
      find "$H2_DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
      local vol
      vol="$(h2_docker_volume_name)"
      if [[ -n "$vol" ]]; then
        docker run --rm -v "${vol}:/data" alpine \
          sh -c 'rm -rf /data/* /data/.[!.]* /data/..?* 2>/dev/null || true'
      fi
      ;;
  esac
}

restore_dump() {
  local dump="$1" db_type user db
  [[ -f "$dump" ]] || die "Dump not found: $dump"
  db_type="$(normalize_db_type "$(env_val MB_DB_TYPE)")"
  user="$(env_val MB_DB_USER)"
  db="$(env_val MB_DB_NAME)"

  echo "Restoring ${dump} into ${db_type}..."
  wipe_app_db

  case "$db_type" in
    postgres)
      if [[ "$dump" == *.sql ]]; then
        compose_cmd exec -T postgres \
          psql -U "$user" -d "$db" -v ON_ERROR_STOP=1 < "$dump"
      else
        compose_cmd exec -T postgres \
          pg_restore -U "$user" -d "$db" --no-owner --role="$user" < "$dump" || true
      fi
      ;;
    mysql)
      compose_cmd exec -T mysql \
        mysql -u"$user" -p"$(env_val MB_DB_PASS)" < "$dump"
      ;;
    h2)
      mkdir -p "$H2_DATA_DIR"
      if [[ "$dump" == *.tgz || "$dump" == *.tar.gz ]]; then
        local vol
        vol="$(h2_docker_volume_name)"
        if [[ -n "$vol" ]]; then
          docker run --rm \
            -v "${vol}:/data" \
            -v "$(cd "$(dirname "$dump")" && pwd):/backup:ro" \
            alpine tar xzf "/backup/$(basename "$dump")" -C /data
        fi
        tar xzf "$dump" -C "$H2_DATA_DIR" 2>/dev/null || true
      else
        die "H2 restore expects a .tgz archive of the H2 data directory"
      fi
      ;;
  esac
}

h2_docker_volume_name() {
  docker volume ls -q --filter name=metabase-h2-data 2>/dev/null | head -1 || true
}

# --- Docker Metabase ------------------------------------------------------

scale_metabase_docker() {
  local tag="$1" db_type replicas
  db_type="$(normalize_db_type "$(env_val MB_DB_TYPE)")"
  replicas="$REPLICAS"
  if [[ "$db_type" == h2 && "$replicas" -gt 1 ]]; then
    echo "H2 cannot be shared across replicas — forcing REPLICAS=1."
    replicas=1
  fi

  need_docker
  mkdir -p letsencrypt
  touch letsencrypt/acme.json
  chmod 600 letsencrypt/acme.json

  start_db_backend "$db_type"
  echo "Ensuring Traefik is up..."
  compose_cmd up -d traefik

  set_env_kv METABASE_VERSION "$tag"
  echo "Pulling metabase/metabase:${tag}..."
  compose_cmd pull metabase

  echo "Recreating ${replicas} Metabase replica(s) on ${tag} (db=${db_type})..."
  compose_cmd stop metabase || true
  compose_cmd up -d --scale "metabase=${replicas}" --force-recreate metabase
}

wait_metabase_docker_healthy() {
  echo "Waiting for Metabase replicas to become healthy..."
  local i=0 statuses
  while (( i < 90 )); do
    statuses="$(compose_cmd ps metabase --format '{{.Status}}' 2>/dev/null || true)"
    if [[ -n "$statuses" ]] && ! grep -qv '(healthy)' <<<"$statuses"; then
      echo "All Metabase replicas healthy."
      compose_cmd ps
      return 0
    fi
    sleep 5
    ((++i))
  done
  echo "Timed out waiting for healthy replicas:" >&2
  compose_cmd ps >&2 || true
  echo "Logs: docker compose logs --tail=100 metabase" >&2
  return 1
}

# --- JAR Metabase ---------------------------------------------------------

stop_jar_quiet() {
  if [[ -f "$JAR_PID_FILE" ]]; then
    local pid
    pid="$(cat "$JAR_PID_FILE" 2>/dev/null || true)"
    if [[ -n "${pid}" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 2
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$JAR_PID_FILE"
  fi
}

stop_jar() {
  if [[ -f "$JAR_PID_FILE" ]]; then
    echo "Stopping JAR Metabase (pid $(cat "$JAR_PID_FILE"))..."
    stop_jar_quiet
    echo "Stopped."
  else
    echo "No JAR pid file at ${JAR_PID_FILE}."
  fi
}

start_metabase_jar() {
  local jar="$1" db_type
  [[ -f "$jar" ]] || die "JAR not found: $jar"
  need_cmd "$JAVA_BIN"

  db_type="$(normalize_db_type "$(env_val MB_DB_TYPE)")"
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$H2_DATA_DIR"

  # External DB for JAR mode still runs in Docker.
  if [[ "$db_type" != h2 ]]; then
    need_docker
    start_db_backend "$db_type"
  fi

  stop_jar_quiet

  local abs_jar
  abs_jar="$(cd "$(dirname "$jar")" && pwd)/$(basename "$jar")"
  set_env_kv METABASE_JAR "$abs_jar"

  # Export Metabase settings for the Java process.
  # shellcheck disable=SC1091
  set -a; source .env; set +a
  export MB_DB_TYPE
  export MB_ENCRYPTION_SECRET_KEY
  export MB_JETTY_PORT="$MB_JAR_PORT"
  export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--Xmx${MB_JAVA_HEAP_MB:-1024}m}"

  if [[ "$db_type" == h2 ]]; then
    export MB_DB_FILE="${H2_DATA_DIR}/metabase"
    unset MB_DB_HOST MB_DB_PORT MB_DB_DBNAME MB_DB_USER MB_DB_PASS || true
  else
    export MB_DB_HOST MB_DB_PORT MB_DB_DBNAME="$MB_DB_NAME" MB_DB_USER MB_DB_PASS
    unset MB_DB_FILE || true
  fi

  echo "Starting JAR: ${abs_jar}"
  echo "  DB type : ${db_type}"
  echo "  Listen  : http://127.0.0.1:${MB_JAR_PORT}"
  echo "  Log     : ${JAR_LOG_FILE}"

  nohup "$JAVA_BIN" -jar "$abs_jar" >>"$JAR_LOG_FILE" 2>&1 &
  echo $! >"$JAR_PID_FILE"
  echo "  PID     : $(cat "$JAR_PID_FILE")"
}

wait_metabase_jar() {
  echo "Waiting for JAR Metabase on :${MB_JAR_PORT}..."
  local i=0
  while (( i < 90 )); do
    if curl -sf "http://127.0.0.1:${MB_JAR_PORT}/api/health" >/dev/null 2>&1; then
      echo "JAR Metabase is healthy."
      return 0
    fi
    if [[ -f "$JAR_PID_FILE" ]] && ! kill -0 "$(cat "$JAR_PID_FILE")" 2>/dev/null; then
      die "JAR process exited early — see ${JAR_LOG_FILE}"
    fi
    sleep 5
    ((++i))
  done
  die "Timed out waiting for JAR health — see ${JAR_LOG_FILE}"
}

show_status() {
  ensure_env_file
  echo "Configured:"
  echo "  METABASE_VERSION=$(env_val METABASE_VERSION)"
  echo "  METABASE_JAR=$(env_val METABASE_JAR)"
  echo "  MB_DB_TYPE=$(env_val MB_DB_TYPE)"
  echo

  if [[ -f "$JAR_PID_FILE" ]] && kill -0 "$(cat "$JAR_PID_FILE")" 2>/dev/null; then
    echo "JAR: running pid=$(cat "$JAR_PID_FILE") port=${MB_JAR_PORT}"
    echo -n "  Reported version: "
    curl -sf "http://127.0.0.1:${MB_JAR_PORT}/api/session/properties" 2>/dev/null \
      | python3 -c 'import sys,json; v=json.load(sys.stdin).get("version",{}); print(v.get("tag","?"), v.get("date",""))' \
      2>/dev/null || echo "(API not ready)"
  else
    echo "JAR: not running"
  fi
  echo

  if command -v docker &>/dev/null && docker compose version &>/dev/null; then
    echo "Docker Metabase:"
    compose_cmd ps metabase 2>/dev/null || echo "  (no metabase service running)"
    local c
    c="$(compose_cmd ps -q metabase 2>/dev/null | head -1 || true)"
    if [[ -n "$c" ]]; then
      echo "  Image: $(docker inspect "$c" --format '{{.Config.Image}}')"
      echo -n "  Reported version: "
      docker exec "$c" curl -sf http://localhost:3000/api/session/properties 2>/dev/null \
        | python3 -c 'import sys,json; v=json.load(sys.stdin).get("version",{}); print(v.get("tag","?"), v.get("date",""))' \
        2>/dev/null || echo "(not ready)"
    fi
  fi
}

usage() {
  cat <<'EOF'
Usage:
  ./migrate-metabase.sh -h
  ./migrate-metabase.sh --help
  ./migrate-metabase.sh status
  ./migrate-metabase.sh stop
  ./migrate-metabase.sh docker <tag>   <mode> [options]
  ./migrate-metabase.sh jar    <path>  <mode> [options]

Runtimes (first argument):
  docker <tag>     Pull/run metabase/metabase:<tag> behind Traefik
  jar <path>       Run a local Metabase .jar with java -jar
  status           Show configured version/DB and running processes
  stop             Stop JAR process and Docker Metabase replicas

Modes (required for docker/jar):
  --fresh                  Backup, wipe app DB, boot target on empty schema
  --restore <dump>         Backup, restore <dump>, then boot target
  --upgrade-only           Backup, keep current DB, boot target
                           (forward upgrades only — not for older builds)

Options:
  -h, --help               Show this help and exit
  --db-type <type>         Application DB backend (default: h2)
                           Values: h2 | postgres | mysql
                           (postgresql / mariadb aliases accepted)
  --fresh                  See Modes
  --restore <dump>         See Modes; <dump> is .dump/.sql (SQL DBs) or .tgz (H2)
  --upgrade-only           See Modes

Environment (optional):
  REPLICAS=3               Docker replica count (forced to 1 when DB is H2)
  MB_JAR_PORT=3000         Host port for JAR mode
  JAVA_BIN=java            Java executable for JAR mode
  BACKUP_DIR=./backups     Where DB backups are written
  H2_DATA_DIR=./h2-data    Local H2 files for JAR mode

Examples:
  ./migrate-metabase.sh docker v0.59.19 --fresh
  ./migrate-metabase.sh docker v0.59.19 --fresh --db-type postgres
  ./migrate-metabase.sh docker v0.55.0 --restore backups/foo.dump --db-type mysql
  ./migrate-metabase.sh docker v0.62.1 --upgrade-only --db-type postgres
  ./migrate-metabase.sh jar ~/Downloads/metabase.jar --fresh
  ./migrate-metabase.sh jar ~/Downloads/metabase.jar --fresh --db-type postgres
  ./migrate-metabase.sh jar ~/Downloads/metabase.jar --upgrade-only --db-type mysql

Notes:
  • Metabase schema migrations are forward-only. Downgrades need --fresh
    or --restore of a dump taken on that older version (or earlier).
  • H2 cannot be shared across replicas; Docker H2 runs with REPLICAS=1.
  • JAR + postgres/mysql still starts the DB container; the JAR connects
    via published host ports (5433 / 3307 by default).
EOF
  exit "${1:-0}"
}

parse_mode_and_db() {
  # Consumes MODE / optional restore path / optional --db-type from "$@".
  # Sets: MODE, RESTORE_PATH, DB_TYPE
  MODE=""
  RESTORE_PATH=""
  DB_TYPE="h2"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --fresh|--upgrade-only)
        MODE="$1"
        shift
        ;;
      --restore)
        MODE="--restore"
        shift
        [[ $# -gt 0 ]] || die "--restore requires a dump path"
        RESTORE_PATH="$1"
        shift
        ;;
      --db-type)
        shift
        [[ $# -gt 0 ]] || die "--db-type requires h2|postgres|mysql"
        DB_TYPE="$(normalize_db_type "$1")"
        shift
        ;;
      -h|--help)
        usage 0
        ;;
      *)
        die "Unknown argument: $1"
        ;;
    esac
  done

  [[ -n "$MODE" ]] || die "Mode required: --fresh | --restore <dump> | --upgrade-only"
}

confirm_mode() {
  local target_desc="$1"
  case "$MODE" in
    --upgrade-only)
      cat <<EOF
WARNING: --upgrade-only keeps the current application DB schema.
Only use this when moving to a NEWER Metabase version. Pointing an
older build at a newer schema usually crashes on startup.
  Target : ${target_desc}
  DB     : ${DB_TYPE}
EOF
      read -rp "Type 'upgrade' to continue: " confirm
      [[ "$confirm" == "upgrade" ]] || die "Aborted"
      ;;
    --fresh)
      cat <<EOF
This will BACK UP then WIPE the application database and boot:
  Target : ${target_desc}
  DB     : ${DB_TYPE}
EOF
      read -rp "Type 'fresh' to continue: " confirm
      [[ "$confirm" == "fresh" ]] || die "Aborted"
      ;;
    --restore)
      cat <<EOF
This will BACK UP, restore ${RESTORE_PATH}, then boot:
  Target : ${target_desc}
  DB     : ${DB_TYPE}
EOF
      read -rp "Type 'restore' to continue: " confirm
      [[ "$confirm" == "restore" ]] || die "Aborted"
      ;;
  esac
}

run_db_prep() {
  case "$MODE" in
    --fresh)
      if [[ "$RUNTIME" == docker ]]; then compose_cmd stop metabase || true; else stop_jar_quiet || true; fi
      wipe_app_db
      ;;
    --restore)
      if [[ "$RUNTIME" == docker ]]; then compose_cmd stop metabase || true; else stop_jar_quiet || true; fi
      restore_dump "$RESTORE_PATH"
      ;;
    --upgrade-only) ;;
  esac
}

# --- main -----------------------------------------------------------------

cmd="${1:-}"
[[ -n "$cmd" ]] || usage 1

case "$cmd" in
  -h|--help) usage 0 ;;
  status)
    ensure_env_file
    show_status
    exit 0
    ;;
  stop)
    ensure_env_file
    stop_jar
    if command -v docker &>/dev/null; then
      compose_cmd stop metabase 2>/dev/null || true
    fi
    exit 0
    ;;
esac

RUNTIME="$cmd"
shift || true

case "$RUNTIME" in
  docker|jar) ;;
  *)
    die "First arg must be 'docker' or 'jar' (got '${RUNTIME}').
See ./migrate-metabase.sh --help"
    ;;
esac

TARGET="${1:-}"
[[ -n "$TARGET" ]] || die "Missing target (Docker tag or path to .jar)"
shift

parse_mode_and_db "$@"
ensure_env_file

if [[ "$RUNTIME" == jar ]]; then
  [[ -f "$TARGET" ]] || die "JAR path does not exist: $TARGET"
  [[ "$TARGET" == *.jar ]] || echo "Warning: '${TARGET}' does not end in .jar" >&2
else
  need_docker
fi

apply_db_type_env "$DB_TYPE" "$RUNTIME"

echo "=== Metabase migration ==="
echo "  Runtime : ${RUNTIME}"
echo "  Target  : ${TARGET}"
echo "  Mode    : ${MODE}"
echo "  DB type : ${DB_TYPE}"
echo "  Replicas: ${REPLICAS} (Docker; H2 forced to 1)"
echo

confirm_mode "$TARGET"

# Bring DB up before backup when possible (skip if nothing running yet).
start_db_backend "$DB_TYPE" || true

BACKUP_FILE="$(backup_db || true)"
[[ -n "${BACKUP_FILE}" ]] && echo "  Pre-change backup: ${BACKUP_FILE}"
echo

run_db_prep

if [[ "$RUNTIME" == docker ]]; then
  # Avoid two runtimes fighting over Traefik / port assumptions.
  stop_jar_quiet || true
  scale_metabase_docker "$TARGET"
  wait_metabase_docker_healthy
  DOMAIN_VAL="$(env_val DOMAIN)"
  echo
  echo "Done (Docker)."
  echo "  URL: https://${DOMAIN_VAL}"
else
  # JAR mode: stop Docker Metabase replicas so they don't share/conflict on DB.
  if command -v docker &>/dev/null; then
    compose_cmd stop metabase 2>/dev/null || true
  fi
  start_metabase_jar "$TARGET"
  wait_metabase_jar
  echo
  echo "Done (JAR)."
  echo "  URL: http://127.0.0.1:${MB_JAR_PORT}"
fi

echo "  Rollback dump (if any): ${BACKUP_FILE:-none}"
echo "  Status: ./migrate-metabase.sh status"
