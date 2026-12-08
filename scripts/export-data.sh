#!/usr/bin/env bash
set -Eeuo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_dir"

if (($# > 1)); then
  echo "Usage: sudo $0 [backup-directory]" >&2
  exit 2
fi

if ! docker info >/dev/null 2>&1; then
  echo "Run this script as a user with Docker access (or with sudo)." >&2
  exit 1
fi

if [[ ! -s .env ]]; then
  echo "Missing .env; refusing to create an incomplete backup." >&2
  exit 1
fi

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
    print(volume.get("name", source))
' <<<"$config_json")

if ((${#config_values[@]} != 4)) || [[ -z "${config_values[0]}" ]]; then
  echo "Could not resolve the Compose project and data volumes." >&2
  exit 1
fi
project_name=${config_values[0]}
postgres_volume=${config_values[1]}
keycloak_volume=${config_values[2]}
minio_volume=${config_values[3]}

if (($# == 1)); then
  backup_dir="$1"
else
  if [[ -n "${SUDO_USER:-}" ]]; then
    user_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  else
    user_home="$HOME"
  fi
  backup_dir="$user_home/journaling-app-backups/$(date +%Y%m%d-%H%M%S)"
fi

mkdir -p -- "$(dirname -- "$backup_dir")"
if ! mkdir -m 700 -- "$backup_dir"; then
  echo "Backup path already exists or could not be created: $backup_dir" >&2
  exit 1
fi
backup_dir="$(cd -- "$backup_dir" && pwd -P)"
chmod 700 "$backup_dir"

for volume in "$postgres_volume" "$keycloak_volume" "$minio_volume"; do
  if ! docker volume inspect "$volume" >/dev/null 2>&1; then
    echo "Required data volume is missing: $volume" >&2
    exit 1
  fi
done

mapfile -t running_services < <("${compose[@]}" ps --services --status running)
restart_running_services() {
  local status=$?
  trap - EXIT
  if ((${#running_services[@]} > 0)); then
    echo "Restarting services that were running before export..."
    if ! "${compose[@]}" start "${running_services[@]}"; then
      echo "Backup finished, but one or more services failed to restart." >&2
      status=1
    fi
  fi
  exit "$status"
}
trap restart_running_services EXIT

install -m 600 .env "$backup_dir/.env"
cat >"$backup_dir/manifest.txt" <<EOF
format=1
created_at=$(date -Is)
compose_project=$project_name
postgres_volume=$postgres_volume
keycloak_db_volume=$keycloak_volume
minio_volume=$minio_volume
EOF
chmod 600 "$backup_dir/manifest.txt"

echo "Stopping services for a consistent database and object-store backup..."
"${compose[@]}" stop

export_volume() {
  local volume=$1
  local archive=$2
  docker run --rm --user 0 --entrypoint tar \
    -v "$volume:/data:ro" \
    postgres:16-alpine \
    -cpf - -C /data . >"$backup_dir/$archive"
  chmod 600 "$backup_dir/$archive"
}

echo "Exporting PostgreSQL, Keycloak, and MinIO data..."
export_volume "$postgres_volume" postgres_data.tar
export_volume "$keycloak_volume" keycloak_db_data.tar
export_volume "$minio_volume" minio_data.tar
(cd "$backup_dir" && sha256sum postgres_data.tar keycloak_db_data.tar minio_data.tar >SHA256SUMS)
chmod 600 "$backup_dir/SHA256SUMS"

if [[ -n "${SUDO_UID:-}" && -n "${SUDO_GID:-}" ]]; then
  if ! chown -R "$SUDO_UID:$SUDO_GID" "$backup_dir"; then
    echo "Could not transfer backup ownership to the invoking user; it may require sudo to access." >&2
  fi
fi

echo "Backup created at: $backup_dir"
