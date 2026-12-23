# Bootstrap (one-time, cluster admin)

Target: Talos Kubernetes cluster on Proxmox, Argo CD in `argocd`, ARC runner
scale set `homelab-runner` in `arc-runners`.

## 1. Namespace + deployer ServiceAccount

```bash
kubectl apply -f deploy/k8s/bootstrap/deployer-rbac.yaml

# GitHub secrets for the Pre-deploy workflow
kubectl -n planthor-backend get secret planthor-deployer-token -o jsonpath='{.data.token}' | base64 -d   # -> KUBE_TOKEN
kubectl -n planthor-backend get secret planthor-deployer-token -o jsonpath='{.data.ca\.crt}'             # -> KUBE_CA (keep base64)
```

## 2. Argo CD CI account (`planthor-ci`)

```bash
# AppProject the app belongs to (planthor-ci cannot create projects)
kubectl apply -n argocd -f deploy/k8s/argocd/appproject.yaml

kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"accounts.planthor-ci":"apiKey"}}'

# Append to the existing policy.csv (keep the current lines!)
kubectl -n argocd edit cm argocd-rbac-cm
#   p, role:planthor-ci, applications, *, planthor/planthor-backend, allow
#   p, role:planthor-ci, projects, get, planthor, allow
#   g, planthor-ci, role:planthor-ci

argocd account generate-token --account planthor-ci   # -> ARGOCD_AUTH_TOKEN
```

If Argo CD itself is managed from the `proxmox-lab` repo, put these changes
there instead of patching the cluster directly.

## 3. MinIO bucket + scoped user for avatars

```bash
mc alias set lab https://s3.honle.fun <root-user> <root-password>   # or port-forward svc/minio 9000
mc mb --ignore-existing lab/planthor-avatars
mc anonymous set download lab/planthor-avatars/avatars   # avatar URLs are public-read

cat > /tmp/planthor-avatars.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
  "Action":["s3:GetObject","s3:PutObject","s3:DeleteObject"],
  "Resource":["arn:aws:s3:::planthor-avatars/*"]}]}
JSON
mc admin policy create lab planthor-avatars-rw /tmp/planthor-avatars.json
mc admin user add lab planthor-backend '<generated-secret>'          # -> MINIO_ACCESS_KEY / MINIO_SECRET_KEY
mc admin policy attach lab planthor-avatars-rw --user planthor-backend
```

## 4. GitHub configuration (repo → Settings → Environments → `production`)

| Name | Kind | Value |
|---|---|---|
| `KUBE_TOKEN`, `KUBE_CA` | secret | from step 1 |
| `ARGOCD_AUTH_TOKEN` | secret | from step 2 |
| `GHCR_PULL_USERNAME`, `GHCR_PULL_TOKEN` | secret | PAT with `read:packages` (cluster pulls `ghcr.io/devops-self-training/planthor-backend`; push uses the workflow `GITHUB_TOKEN`) |
| `MINIO_ACCESS_KEY`, `MINIO_SECRET_KEY` | secret | from step 3 |
| `QUARTZ_DB_PASSWORD` (letters/digits), `MONGODB_CONNECTION_STRING`, `MEDIATR_LICENSE_KEY`, `KEYCLOAK_CLIENT_SECRET`, `STRAVA_*` | secret | app config |
| `ARGOCD_SERVER` | variable (optional) | default `argocd-server.argocd.svc.cluster.local` |

Keep the secret values in `deploy/env/production.env` (gitignored, template
`deploy/env/production.env.example`) and push them with
`./deploy/k8s/scripts/sync-github-env.sh production`.

## 5. Staging environment (`planthor-backend-staging`)

Deployed automatically by `cd-pre-deploy.yml` on every push to `main`. Same cluster,
own namespace, own Argo CD app `planthor-backend-staging`. MongoDB: the production
Atlas cluster, databases `planthordb_staging` and `strava_activity_sync_adapter_db_staging`
(`overlays/staging/config.env`).

```bash
# 5.1 Namespace + namespace-scoped deployer (separate token from production)
kubectl apply -f deploy/k8s/bootstrap/deployer-rbac-staging.yaml
kubectl -n planthor-backend-staging get secret planthor-deployer-token -o jsonpath='{.data.token}' | base64 -d   # -> staging KUBE_TOKEN
kubectl -n planthor-backend-staging get secret planthor-deployer-token -o jsonpath='{.data.ca\.crt}'             # -> staging KUBE_CA

# 5.2 Argo CD: AppProject now also allows the staging namespace
kubectl apply -n argocd -f deploy/k8s/argocd/appproject.yaml
kubectl -n argocd edit cm argocd-rbac-cm
#   p, role:planthor-ci, applications, *, planthor/planthor-backend-staging, allow

# 5.3 MinIO: staging bucket, granted to the existing planthor-backend user
mc mb --ignore-existing lab/planthor-avatars-staging
mc anonymous set download lab/planthor-avatars-staging/avatars
cat > /tmp/planthor-avatars.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
  "Action":["s3:GetObject","s3:PutObject","s3:DeleteObject"],
  "Resource":["arn:aws:s3:::planthor-avatars/*","arn:aws:s3:::planthor-avatars-staging/*"]}]}
JSON
mc admin policy create lab planthor-avatars-rw /tmp/planthor-avatars.json   # updates the policy
```

5.4 DNS: point `staging-api.planthor.space` at the ingress (Cloudflare, like `api.planthor.space`).
Strava: the app's *Authorization Callback Domain* must accept `staging-api.planthor.space`.

5.5 MongoDB Atlas: create a database user for staging with `readWrite` on
`planthordb_staging` and `strava_activity_sync_adapter_db_staging` only, so staging
cannot touch production data. Its connection string is `MONGODB_CONNECTION_STRING`.

5.6 GitHub: create the environment `staging`
(Settings → Environments, **no** required reviewers, deployment branch `main` only):

| Name | Kind | Value |
|---|---|---|
| `KUBE_TOKEN`, `KUBE_CA` | secret | from 5.1 (staging token, not the production one) |
| `ARGOCD_AUTH_TOKEN` | secret | same `planthor-ci` token as production |
| `MONGODB_CONNECTION_STRING` | secret | staging Atlas user from 5.5 (same cluster as production) |
| `QUARTZ_DB_PASSWORD` (letters/digits) | secret | new value for staging |
| `GHCR_PULL_USERNAME`, `GHCR_PULL_TOKEN`, `MINIO_ACCESS_KEY`, `MINIO_SECRET_KEY`, `MEDIATR_LICENSE_KEY`, `KEYCLOAK_CLIENT_SECRET`, `STRAVA_*` | secret | same as production (or staging-specific values) |
| `ARGOCD_SERVER` | variable (optional) | default `argocd-server.argocd.svc.cluster.local` |

Keep these values in `deploy/env/staging.env` (gitignored, template
`deploy/env/staging.env.example`, back it up in a password manager) and push them with
`./deploy/k8s/scripts/sync-github-env.sh staging`. GitHub secrets are write-only, so
that file is the only readable copy.

