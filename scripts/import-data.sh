#!/usr/bin/env bash
set -Eeuo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
caller_dir="$PWD"
cd "$repo_dir"

if (($# != 1)); then
  echo "Usage: sudo $0 backup-directory" >&2
  exit 2
fi

if ! docker info >/dev/null 2>&1; then
  echo "Run this script as a user with Docker access (or with sudo)." >&2
  exit 1
fi

backup_arg=$1
if [[ "$backup_arg" != /* ]]; then
  backup_arg="$caller_dir/$backup_arg"
fi
backup_dir="$(cd -- "$backup_arg" 2>/dev/null && pwd -P)" || {
  echo "Backup directory does not exist: $backup_arg" >&2
  exit 1
}
for file in .env manifest.txt SHA256SUMS postgres_data.tar keycloak_db_data.tar minio_data.tar; do
  if [[ ! -s "$backup_dir/$file" ]]; then
    echo "Backup is incomplete; missing $file" >&2
    exit 1
  fi
done

if ! grep -qx 'format=1' "$backup_dir/manifest.txt"; then
  echo "Unsupported or invalid backup format." >&2
  exit 1
fi

(cd "$backup_dir" && sha256sum --check --status SHA256SUMS) || {
  echo "Backup checksum validation failed; refusing to import." >&2
  exit 1
}

python3 - "$backup_dir" <<'PY'
import pathlib
import sys
import tarfile

backup = pathlib.Path(sys.argv[1])
for archive in ("postgres_data.tar", "keycloak_db_data.tar", "minio_data.tar"):
    with tarfile.open(backup / archive, "r:") as tar:
        for member in tar:
            path = pathlib.PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts:
                raise SystemExit(f"Unsafe path in {archive}: {member.name}")
            if member.isdev() or member.isfifo():
                raise SystemExit(f"Unsupported special file in {archive}: {member.name}")
            if member.issym() or member.islnk():
                target = pathlib.PurePosixPath(member.linkname)
                if target.is_absolute() or ".." in target.parts:
                    raise SystemExit(f"Unsafe link in {archive}: {member.name}")
PY

required_env=(
  DB_NAME DB_USER DB_PASSWORD
  KEYCLOAK_ADMIN KEYCLOAK_ADMIN_PASSWORD KEYCLOAK_DB_PASSWORD
  KONG_GATEWAY_SECRET
  TRADE_API_CLIENT_SECRET BROKER_INTEGRATION_CLIENT_SECRET
  MINIO_ROOT_USER MINIO_ROOT_PASSWORD MINIO_BUCKET
  CREDENTIALS_ENCRYPTION_KEY
)
for key in "${required_env[@]}"; do
  if ! grep -qE "^[[:space:]]*${key}=" "$backup_dir/.env"; then
    echo "Backup .env is missing required setting: $key" >&2
    exit 1
  fi
done

env_backup=
if [[ -e .env ]]; then
  env_backup=".env.before-import-$(date +%Y%m%d-%H%M%S)"
  if [[ -e "$env_backup" ]]; then
    echo "Environment backup path already exists: $env_backup" >&2
    exit 1
  fi
  cp -p .env "$env_backup"
  chmod 600 "$env_backup"
fi
env_installed=false
created_volumes=()
import_succeeded=false
rollback_failed_import() {
  local status=$?
  trap - EXIT
  if [[ "$import_succeeded" != true && "$env_installed" == true && ${#created_volumes[@]} -eq 0 ]]; then
    if [[ -n "$env_backup" ]]; then
      cp -p "$env_backup" .env
      rm -f -- "$env_backup"
    else
      rm -f .env
    fi
  fi
  if [[ "$import_succeeded" != true && ${#created_volumes[@]} -gt 0 ]]; then
    echo "Import stopped after creating volumes; they were preserved for inspection:" >&2
    printf '  %s\n' "${created_volumes[@]}" >&2
    echo "Do not rerun import over these volumes without checking them first." >&2
  fi
  exit "$status"
}
trap rollback_failed_import EXIT

if [[ $EUID -eq 0 && -n "$env_backup" ]]; then
  install -m 600 -o "$(stat -c '%u' "$env_backup")" -g "$(stat -c '%g' "$env_backup")" "$backup_dir/.env" .env
elif [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
  user_ids="$(id -u "$SUDO_USER"):$(id -g "$SUDO_USER")"
  install -m 600 -o "${user_ids%:*}" -g "${user_ids#*:}" "$backup_dir/.env" .env
else
  install -m 600 "$backup_dir/.env" .env
fi
env_installed=true

compose=(docker compose --project-directory "$repo_dir" -f "$repo_dir/docker-compose.yml")
config_json="$("${compose[@]}" config --format json)"
mapfile -t config_values < <(python3 -c '
import json, sys

config = json.load(sys.stdin)
targets = {
    "postgres": ("postgres", "/var/lib/postgresql/data"),
    "keycloak": ("keycloak-db", "/var/lib/postgresql/data"),
    "minio": ("minio", "/bitnami/minio/data"),
}
print(config.get("name", ""))
for label, (service_name, target) in targets.items():
    mounts = [
        mount for mount in config["services"][service_name].get("volumes", [])
        if mount["type"] == "volume" and mount["target"] == target
    ]
    if len(mounts) != 1:
        raise SystemExit(f"Expected one volume for {service_name}:{target}")
    source = mounts[0]["source"]
    volume = config["volumes"][source]
    if volume.get("external", False):
        raise SystemExit(f"{source} is external; import expects Compose-managed volumes")
    print(volume.get("name", source))
' <<<"$config_json")

if ((${#config_values[@]} != 4)) || [[ -z "${config_values[0]}" ]]; then
  echo "Could not resolve the Compose project and data volumes." >&2
  exit 1
fi
project_name=${config_values[0]}
logical_volumes=(postgres_data keycloak_db_data minio_data)
volumes=("${config_values[@]:1}")
archives=(postgres_data.tar keycloak_db_data.tar minio_data.tar)

for volume in "${volumes[@]}"; do
  if docker volume inspect "$volume" >/dev/null 2>&1; then
    echo "Target volume already exists: $volume" >&2
    echo "Import only into fresh volumes; existing data was not changed." >&2
    exit 1
  fi
done

echo "Stopping the current Compose project without deleting its volumes..."
"${compose[@]}" down --remove-orphans

for index in "${!volumes[@]}"; do
  docker volume create \
    --label "com.docker.compose.project=$project_name" \
    --label "com.docker.compose.volume=${logical_volumes[$index]}" \
    "${volumes[$index]}" >/dev/null
  created_volumes+=("${volumes[$index]}")
done

restore_volume() {
  local volume=$1
  local archive=$2
  docker run --rm --user 0 --entrypoint tar \
    -v "$volume:/data" \
    -v "$backup_dir:/backup:ro" \
    postgres:16-alpine \
    -xpf "/backup/$archive" -C /data
}

echo "Importing PostgreSQL, Keycloak, and MinIO data..."
restore_volume "${volumes[0]}" "${archives[0]}"
restore_volume "${volumes[1]}" "${archives[1]}"
restore_volume "${volumes[2]}" "${archives[2]}"
docker run --rm --user 0 --entrypoint chown \
  -v "${volumes[2]}:/data" postgres:16-alpine \
  -R 1001:1001 /data

echo "Starting the imported app..."
"${compose[@]}" up -d --build
"${compose[@]}" ps

import_succeeded=true
if [[ -n "$env_backup" ]]; then
  echo "Previous .env saved at: $env_backup"
fi
echo "Import completed using project: $project_name"
