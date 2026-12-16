#!/usr/bin/env bash
# Idempotently creates the Secrets the planthor-backend namespace needs:
#   ghcr-pull-secret          image pull secret for GHCR
#   quartz-postgres           password of the in-cluster Quartz PostgreSQL
#   mongodb                   root user + key file of the in-cluster MongoDB
#                             (staging only; created when MONGO_ROOT_PASSWORD is set)
#   planthor-backend-secrets  app settings (env vars)
# The namespace must already exist (deploy/k8s/bootstrap/deployer-rbac*.yaml).
# Secrets are intentionally NOT tracked by Argo CD / git.
#
# Required env:
#   GHCR_USERNAME, GHCR_TOKEN   PAT with read:packages for ghcr.io/devops-self-training/planthor-backend
#   QUARTZ_DB_PASSWORD          password for the in-cluster Quartz PostgreSQL
#                               (letters/digits recommended: it is embedded in a connection string)
#   ConnectionStrings__PlanthorDbContext  (unless MONGO_ROOT_PASSWORD is set),
#   MediatR__LicenseKey, Authentication__Keycloak__ClientSecret,
#   Strava__ClientId, Strava__ClientSecret, Strava__WebhookVerifyToken,
#   Strava__StateEncryptionKey, Storage__S3__AccessKey, Storage__S3__SecretKey
# Optional env:
#   ConnectionStrings__Quartz   override; default points at the in-cluster quartz-postgres
#   MONGO_ROOT_PASSWORD         in-cluster MongoDB (components/mongodb). Creates the
#                               `mongodb` Secret and, if ConnectionStrings__PlanthorDbContext
#                               is unset, points the app at mongodb-0.mongodb.
#                               Letters/digits only: it is embedded in a connection string.
#   Storage__Azure__ConnectionString, NAMESPACE (default planthor-backend)
#
# NOTE: QUARTZ_DB_PASSWORD / MONGO_ROOT_PASSWORD are applied by the database only when
# its volume is first initialised. Changing them later requires changing the password
# inside the database too (ALTER USER / db.changeUserPassword).
set -euo pipefail

NAMESPACE="${NAMESPACE:-planthor-backend}"

required=(
  GHCR_USERNAME GHCR_TOKEN QUARTZ_DB_PASSWORD
  MediatR__LicenseKey Authentication__Keycloak__ClientSecret
  Strava__ClientId Strava__ClientSecret Strava__WebhookVerifyToken Strava__StateEncryptionKey
  Storage__S3__AccessKey Storage__S3__SecretKey
)
missing=()
for v in "${required[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    missing+=("$v")
  fi
done
if [[ -z "${ConnectionStrings__PlanthorDbContext:-}" && -z "${MONGO_ROOT_PASSWORD:-}" ]]; then
  missing+=("ConnectionStrings__PlanthorDbContext (or MONGO_ROOT_PASSWORD)")
fi
if (( ${#missing[@]} )); then
  echo "Missing required env: ${missing[*]}" >&2
  exit 1
fi

# Default Quartz connection string -> in-cluster PostgreSQL (deploy/k8s/base/postgres/).
: "${ConnectionStrings__Quartz:=Host=quartz-postgres;Port=5432;Database=quartz;Username=quartz;Password=${QUARTZ_DB_PASSWORD}}"

# Default MongoDB connection string -> in-cluster single-node replica set (staging).
if [[ -n "${MONGO_ROOT_PASSWORD:-}" ]]; then
  : "${ConnectionStrings__PlanthorDbContext:=mongodb://root:${MONGO_ROOT_PASSWORD}@mongodb-0.mongodb:27017/?authSource=admin&directConnection=true}"
fi

kubectl create secret docker-registry ghcr-pull-secret \
  --namespace "$NAMESPACE" \
  --docker-server=ghcr.io \
  --docker-username="$GHCR_USERNAME" \
  --docker-password="$GHCR_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f -

# Build env files (mode 600) instead of passing values as CLI args.
umask 077
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

printf 'password=%s\n' "$QUARTZ_DB_PASSWORD" > "$tmp_dir/postgres.env"
kubectl create secret generic quartz-postgres \
  --namespace "$NAMESPACE" \
  --from-env-file="$tmp_dir/postgres.env" \
  --dry-run=client -o yaml | kubectl apply -f -

if [[ -n "${MONGO_ROOT_PASSWORD:-}" ]]; then
  # Key file derived from the password: stable across runs, nothing extra to store.
  # 128 hex chars: within the 6-1024 base64-alphabet characters mongod requires.
  printf 'mongodb-keyfile:%s' "$MONGO_ROOT_PASSWORD" | sha512sum | cut -d' ' -f1 \
    | tr -d '\n' > "$tmp_dir/keyfile"
  printf 'root' > "$tmp_dir/username"
  printf '%s' "$MONGO_ROOT_PASSWORD" > "$tmp_dir/password"
  kubectl create secret generic mongodb \
    --namespace "$NAMESPACE" \
    --from-file=username="$tmp_dir/username" \
    --from-file=password="$tmp_dir/password" \
    --from-file=keyfile="$tmp_dir/keyfile" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

app_keys=(
  ConnectionStrings__PlanthorDbContext ConnectionStrings__Quartz
  MediatR__LicenseKey Authentication__Keycloak__ClientSecret
  Strava__ClientId Strava__ClientSecret Strava__WebhookVerifyToken Strava__StateEncryptionKey
  Storage__S3__AccessKey Storage__S3__SecretKey
  Storage__Azure__ConnectionString
)
: > "$tmp_dir/app.env"
for k in "${app_keys[@]}"; do
  if [[ -n "${!k:-}" ]]; then
    printf '%s=%s\n' "$k" "${!k}" >> "$tmp_dir/app.env"
  fi
done

kubectl create secret generic planthor-backend-secrets \
  --namespace "$NAMESPACE" \
  --from-env-file="$tmp_dir/app.env" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "Secrets applied in namespace $NAMESPACE."
