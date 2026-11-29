#!/usr/bin/env bash
# Local-only PostgreSQL for the handshake e2e simulation.
# This NEVER touches hosted Supabase: it only manages a local Docker container.
set -euo pipefail

readonly CONTAINER="handshake-e2e-pg"
readonly IMAGE="postgres:16-alpine"
readonly HOST="127.0.0.1"
readonly PORT="55432"
readonly DB="handshake"
readonly USER="handshake"
readonly PASSWORD="handshake"
readonly DATABASE_URL="postgresql://${USER}:${PASSWORD}@${HOST}:${PORT}/${DB}"

echo "==> Local e2e postgres: container=${CONTAINER} image=${IMAGE}"

# Idempotent: remove any prior container with this name (and its port binding).
if docker container inspect "${CONTAINER}" >/dev/null 2>&1; then
  echo "==> Removing existing container ${CONTAINER}"
  docker rm -f "${CONTAINER}" >/dev/null
fi

echo "==> Starting ${CONTAINER} on ${HOST}:${PORT}"
docker run --detach \
  --name "${CONTAINER}" \
  --env "POSTGRES_DB=${DB}" \
  --env "POSTGRES_USER=${USER}" \
  --env "POSTGRES_PASSWORD=${PASSWORD}" \
  --publish "${HOST}:${PORT}:5432" \
  "${IMAGE}" >/dev/null

# Readiness: pg_isready from inside the container, with a bounded retry loop.
echo "==> Waiting for readiness (pg_isready via docker exec)"
ready=0
for attempt in $(seq 1 60); do
  if ! docker container inspect "${CONTAINER}" >/dev/null 2>&1; then
    echo "ERROR: ${CONTAINER} exited during startup" >&2
    docker logs "${CONTAINER}" 2>&1 | tail -n 40 >&2 || true
    exit 1
  fi
  if docker exec "${CONTAINER}" pg_isready -U "${USER}" -d "${DB}" >/dev/null 2>&1; then
    ready=1
    break
  fi
  if (( attempt % 10 == 0 )); then
    echo "    still waiting (${attempt}s)"
  fi
  sleep 1
done

if (( ready == 0 )); then
  echo "ERROR: postgres did not become ready within 60s" >&2
  docker logs "${CONTAINER}" 2>&1 | tail -n 40 >&2 || true
  exit 1
fi

# pg_isready can answer while init is still finishing; confirm a real query works.
for attempt in $(seq 1 30); do
  if docker exec "${CONTAINER}" psql -U "${USER}" -d "${DB}" -tAc 'select 1' >/dev/null 2>&1; then
    break
  fi
  if (( attempt == 30 )); then
    echo "ERROR: pg_isready answered but 'select 1' still fails" >&2
    exit 1
  fi
  sleep 1
done

echo "==> Postgres ready"
echo "DATABASE_URL=${DATABASE_URL}"
