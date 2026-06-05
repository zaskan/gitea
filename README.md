# Gitea Cluster Deployment

Deploy a single-instance [Gitea](https://gitea.com) with embedded PostgreSQL to OpenShift or Kubernetes using Kustomize manifests and helper scripts.

## Quick start

```bash
# 1. Configure secrets (see Configuration below)
# 2. Install
./deploy/install.sh

# 3. Uninstall
./deploy/uninstall.sh
```

The install script auto-detects OpenShift (`oc`) or Kubernetes (`kubectl`), applies the correct overlay, creates the admin user, and syncs `ROOT_URL` when needed.

Open the URL printed at the end and sign in with credentials from [`deploy/base/gitea-secret.yaml`](deploy/base/gitea-secret.yaml).

## Architecture

| Component | Image | Storage |
|-----------|-------|---------|
| Gitea | `docker.gitea.com/gitea:1.24-rootless` | 10Gi PVC (`gitea-data`) |
| PostgreSQL | `postgres:16-alpine` | 5Gi PVC (`postgres-data`) |

External access:

- **OpenShift** — `Route` with edge TLS (OpenShift router default cert; cert-manager optional)
- **Kubernetes** — `Ingress` (cert-manager TLS optional)

Admin user is created by `install.sh` via `gitea admin user create` inside the running Gitea pod.

```
                    ┌─────────────┐
  Internet ────────►│ Route/Ingress│
                    └──────┬──────┘
                           │
                    ┌──────▼──────┐
                    │ gitea-http  │ :3000
                    └──────┬──────┘
                           │
              ┌────────────┼────────────┐
              │            │            │
       ┌──────▼──────┐     │     ┌──────▼──────┐
       │    Gitea    │     │     │  PostgreSQL │
       │  (10Gi PVC) │─────┘     │  (5Gi PVC)  │
       └─────────────┘           └─────────────┘
```

## Directory layout

```
deploy/
├── install.sh                 # Deploy script
├── uninstall.sh               # Remove deployment
├── base/
│   ├── config/
│   │   ├── host.env           # External hostname and ROOT_URL
│   │   ├── host.env.example
│   │   ├── cert.env           # ENABLE_CERT_MANAGER + ClusterIssuer
│   │   └── cert.env.example
│   ├── kustomization.yaml
│   ├── namespace.yaml
│   ├── postgres-*.yaml        # DB secret, PVC, deployment, service
│   └── gitea-*.yaml           # App secret, PVC, config, deployment, service
└── overlays/
    ├── openshift/             # Route + SCC-safe security contexts
    └── kubernetes/            # Ingress + standard security contexts
```

## Namespace

All resources deploy to the **`gitea`** namespace. The install script creates it automatically if it does not already exist.

## Prerequisites

- `oc` (OpenShift) or `kubectl` (Kubernetes), logged in to a cluster
- Default `StorageClass` for persistent volumes
- Permission to create namespaces and deploy workloads
- For Kubernetes: an Ingress controller (nginx, traefik, etc.)
- **Optional:** cert-manager with an existing **ClusterIssuer** (set `ENABLE_CERT_MANAGER=true`)
- **OpenShift + cert-manager:** [cert-manager/openshift-routes](https://github.com/cert-manager/openshift-routes) controller

## Configuration

### 1. Host and ROOT_URL

```bash
cp deploy/base/config/host.env.example deploy/base/config/host.env
```

Edit `deploy/base/config/host.env`:

| Scenario | `GITEA_HOST` | `GITEA__server__ROOT_URL` |
|----------|--------------|---------------------------|
| Known hostname | `gitea.example.com` | `https://gitea.example.com/` |
| OpenShift (default) | auto-composed by `install.sh` | `https://gitea-gitea.apps.<cluster-domain>/` |

You can also pass `--host gitea.example.com` to `install.sh` instead of editing the file.

### 2. TLS / cert-manager (optional, default off)

```bash
cp deploy/base/config/cert.env.example deploy/base/config/cert.env
```

Edit `deploy/base/config/cert.env`:

```env
ENABLE_CERT_MANAGER=false
CLUSTER_ISSUER=letsencrypt-prod-http01
```

| `ENABLE_CERT_MANAGER` | Behavior |
|-----------------------|----------|
| `false` (default) | OpenShift router default cert / plain Ingress |
| `true` | cert-manager provisions TLS via your ClusterIssuer |

Enable for one install:

```bash
./deploy/install.sh --enable-cert-manager
```

**OpenShift:** when enabled, Route annotations trigger cert-manager to populate `spec.tls.certificate` and `spec.tls.key`.

**Kubernetes:** when enabled, Ingress gets `cert-manager.io/cluster-issuer` and a `gitea-tls` secret.

### 3. Secrets

Replace placeholder values before production use.

**PostgreSQL** — [`deploy/base/postgres-secret.yaml`](deploy/base/postgres-secret.yaml):

| Key | Description |
|-----|-------------|
| `POSTGRES_USER` | Database user (default `gitea`) |
| `POSTGRES_PASSWORD` | Database password |
| `POSTGRES_DB` | Database name (default `gitea`) |

**Gitea** — [`deploy/base/gitea-secret.yaml`](deploy/base/gitea-secret.yaml):

| Key | Description |
|-----|-------------|
| `SECRET_KEY` | Gitea secret key — generate with `openssl rand -hex 32` |
| `ADMIN_USER` | Initial admin username (default `giteaadmin`) |
| `ADMIN_PASSWORD` | Initial admin password |
| `ADMIN_EMAIL` | Initial admin email |

## install.sh

```bash
chmod +x deploy/install.sh
./deploy/install.sh [OPTIONS]
```

### Options

| Option | Description |
|--------|-------------|
| `-p, --platform PLATFORM` | `openshift` or `kubernetes` (default: auto-detect) |
| `-h, --host HOSTNAME` | Set external hostname and ROOT_URL |
| `--enable-cert-manager` | Enable cert-manager TLS (overrides cert.env) |
| `--skip-config-check` | Skip warnings for placeholder secrets |
| `--help` | Show usage |

### Examples

```bash
./deploy/install.sh
./deploy/install.sh --platform openshift
./deploy/install.sh --platform kubernetes --host gitea.example.com
./deploy/install.sh --enable-cert-manager
```

### What the script does

1. Detects OpenShift or Kubernetes CLI
2. Creates `host.env` and `cert.env` from examples if missing
3. Warns if placeholder secrets or missing ClusterIssuer are detected
4. Creates the `gitea` namespace if it does not exist
5. On OpenShift, creates ServiceAccount and grants `nonroot-v2` SCC
6. Applies the correct Kustomize overlay
7. Waits for PostgreSQL and Gitea deployments
8. Creates admin user via `oc exec` / `kubectl exec` into the Gitea pod
9. Applies or removes cert-manager TLS based on `ENABLE_CERT_MANAGER`
10. Syncs `ROOT_URL` to the Route/Ingress hostname when needed
11. Prints URL, admin credentials, and TLS status

## uninstall.sh

```bash
chmod +x deploy/uninstall.sh
./deploy/uninstall.sh [OPTIONS]
```

### Options

| Option | Description |
|--------|-------------|
| `-p, --platform PLATFORM` | `openshift` or `kubernetes` (default: auto-detect) |
| `--keep-data` | Delete workloads but keep PVCs |
| `--delete-namespace` | Delete the namespace after removing resources |
| `--yes` | Skip confirmation prompt |
| `--help` | Show usage |

### Examples

```bash
./deploy/uninstall.sh
./deploy/uninstall.sh --keep-data
./deploy/uninstall.sh --delete-namespace --yes
```

## Manual deployment

### OpenShift

```bash
CLUSTER_DOMAIN=$(oc get ingresses.config cluster -o jsonpath='{.spec.domain}')
cat > deploy/base/config/host.env <<EOF
GITEA_HOST=gitea-gitea.apps.${CLUSTER_DOMAIN}
GITEA__server__ROOT_URL=https://gitea-gitea.apps.${CLUSTER_DOMAIN}/
EOF

oc apply -k deploy/overlays/openshift
oc wait --for=condition=available deployment/gitea -n gitea --timeout=300s
oc get route gitea -n gitea
```

### Kubernetes

```bash
kubectl apply -k deploy/overlays/kubernetes
kubectl wait --for=condition=available deployment/gitea -n gitea --timeout=300s
kubectl get ingress -n gitea
```

## First login

Gitea starts with `INSTALL_LOCK=true` (no web installer). `install.sh` creates the admin account by exec'ing into the Gitea pod with `--config /data/gitea/conf/app.ini`.

Credentials come from `gitea-secret`:

- **Username:** `ADMIN_USER` (default `giteaadmin`)
- **Password:** `ADMIN_PASSWORD`

Verify the admin user exists:

```bash
oc exec -n gitea deployment/gitea -- \
  gitea --config /data/gitea/conf/app.ini admin user list
```

### Manual admin recovery

```bash
oc exec -n gitea deployment/gitea -- \
  gitea --config /data/gitea/conf/app.ini admin user create --admin \
  --username giteaadmin \
  --password '<your-password>' \
  --email admin@example.com \
  --must-change-password=false
```

If the user already exists:

```bash
oc exec -n gitea deployment/gitea -- \
  gitea --config /data/gitea/conf/app.ini admin user change-password \
  --username giteaadmin \
  --password '<your-password>'
```

## Verification

```bash
# OpenShift
curl -k "https://$(oc get route gitea -n gitea -o jsonpath='{.spec.host}')/api/healthz"

# Kubernetes
curl -k "https://gitea.example.com/api/healthz"
```

Expected response: HTTP 200 with `"status": "pass"`.

### TLS certificate status

```bash
oc get certificate -n gitea
oc get route gitea -n gitea -o yaml | grep -A5 'tls:'
kubectl get secret gitea-tls -n gitea
```

## Troubleshooting

### PVC stays Pending

Confirm a default `StorageClass` exists: `kubectl get storageclass`

### `s6-svscan: fatal: unable to open .s6-svscan/lock: Permission denied`

This deployment uses the **rootless** image (`1.24-rootless`). Re-apply with `./deploy/install.sh --platform openshift`.

### `serviceaccount "gitea" not found`

```bash
oc apply -f deploy/base/gitea-serviceaccount.yaml -n gitea
oc adm policy add-scc-to-user nonroot-v2 -z gitea -n gitea
oc rollout restart deployment/gitea -n gitea
```

### Pod fails SCC check (OpenShift)

```bash
oc adm policy add-scc-to-user nonroot-v2 -z gitea -n gitea
oc rollout restart deployment/gitea -n gitea
```

### Wrong links or redirects (ROOT_URL mismatch)

`GITEA__server__ROOT_URL` must match the external URL exactly. Re-run `./deploy/install.sh`.

### Admin credentials not working

Re-run `./deploy/install.sh` or use the manual recovery commands above.

### TLS certificate not issued

cert-manager TLS is disabled by default. Set `ENABLE_CERT_MANAGER=true` in `deploy/base/config/cert.env`, then:

1. `oc get pods -n cert-manager`
2. `oc get clusterissuer`
3. Confirm [openshift-routes](https://github.com/cert-manager/openshift-routes) controller is installed (OpenShift)
4. `oc describe certificate -n gitea`

## Security notes

- Replace all placeholder secrets before production
- OpenShift uses the rootless image with `runAsUser: 1000` and `nonroot-v2` SCC
- Kubernetes sets `runAsUser: 1000` for Gitea and `runAsUser: 70` for PostgreSQL
- TLS via cert-manager is opt-in (`ENABLE_CERT_MANAGER=true`)

## Out of scope

- SSH Git access (HTTP/HTTPS Git via the web UI works)
- High availability / multiple replicas
- Automated backups
