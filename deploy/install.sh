#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE="gitea"
PLATFORM=""
HOST_ENV_FILE="${SCRIPT_DIR}/base/config/host.env"
HOST_ENV_EXAMPLE="${SCRIPT_DIR}/base/config/host.env.example"
CERT_ENV_FILE="${SCRIPT_DIR}/base/config/cert.env"
CERT_ENV_EXAMPLE="${SCRIPT_DIR}/base/config/cert.env.example"
TIMEOUT="300s"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Deploy Gitea with embedded PostgreSQL to OpenShift or Kubernetes.

Options:
  -p, --platform PLATFORM   Target platform: openshift or kubernetes
                            (default: auto-detect from oc/kubectl)
  -h, --host HOSTNAME       External hostname for Gitea (optional)
  --enable-cert-manager     Enable cert-manager TLS (overrides cert.env)
  --skip-config-check       Skip warning when placeholder secrets are detected
  --help                    Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") --platform openshift
  $(basename "$0") --platform kubernetes --host gitea.example.com
EOF
}

log() {
  printf '[install] %s\n' "$*"
}

die() {
  printf '[install] ERROR: %s\n' "$*" >&2
  exit 1
}

SKIP_CONFIG_CHECK=false
CUSTOM_HOST=""
ENABLE_CERT_MANAGER=""
GITEA_CONFIG="/data/gitea/conf/app.ini"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--platform)
      PLATFORM="$2"
      shift 2
      ;;
    -h|--host)
      CUSTOM_HOST="$2"
      shift 2
      ;;
    --enable-cert-manager)
      ENABLE_CERT_MANAGER="true"
      shift
      ;;
    --skip-config-check)
      SKIP_CONFIG_CHECK=true
      shift
      ;;
    --help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (run with --help)"
      ;;
  esac
done

detect_platform() {
  if [[ -n "${PLATFORM}" ]]; then
    case "${PLATFORM}" in
      openshift|kubernetes) ;;
      *) die "Invalid platform '${PLATFORM}'. Use openshift or kubernetes." ;;
    esac
    return
  fi

  if command -v oc >/dev/null 2>&1 && oc whoami >/dev/null 2>&1; then
    PLATFORM="openshift"
    return
  fi

  if command -v kubectl >/dev/null 2>&1 && kubectl cluster-info >/dev/null 2>&1; then
    PLATFORM="kubernetes"
    return
  fi

  die "Could not detect platform. Log in with 'oc' or 'kubectl', or pass --platform."
}

select_cli() {
  if [[ "${PLATFORM}" == "openshift" ]]; then
    command -v oc >/dev/null 2>&1 || die "'oc' is required for OpenShift deployments."
    CLI="oc"
  else
    if command -v kubectl >/dev/null 2>&1; then
      CLI="kubectl"
    elif command -v oc >/dev/null 2>&1; then
      CLI="oc"
    else
      die "'kubectl' is required for Kubernetes deployments."
    fi
  fi
}

get_cluster_domain() {
  local domain
  domain=$("${CLI}" get ingresses.config cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)

  if [[ -z "${domain}" ]]; then
    local sample_host
    sample_host=$("${CLI}" get route -n openshift-console console -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ "${sample_host}" == *".apps."* ]]; then
      domain="${sample_host#*.apps.}"
    fi
  fi

  printf '%s' "${domain}"
}

write_host_config() {
  local host="$1"
  cat > "${HOST_ENV_FILE}" <<EOF
GITEA_HOST=${host}
GITEA__server__ROOT_URL=https://${host}/
EOF
}

ensure_host_config() {
  if [[ -n "${CUSTOM_HOST}" ]]; then
    log "Setting host to ${CUSTOM_HOST}"
    write_host_config "${CUSTOM_HOST}"
    return
  fi

  if [[ "${PLATFORM}" == "openshift" ]]; then
    configure_openshift_host
    return
  fi

  if [[ ! -f "${HOST_ENV_FILE}" ]]; then
    log "Creating ${HOST_ENV_FILE} from example."
    cp "${HOST_ENV_EXAMPLE}" "${HOST_ENV_FILE}"
  fi
}

configure_openshift_host() {
  local domain host
  domain="$(get_cluster_domain)"
  [[ -n "${domain}" ]] || die "Could not detect OpenShift cluster domain"

  host="gitea-gitea.apps.${domain}"
  log "Composing route host: ${host}"
  write_host_config "${host}"
}

read_cert_env() {
  local key="$1"
  grep "^${key}=" "${CERT_ENV_FILE}" 2>/dev/null | cut -d= -f2- || true
}

ensure_cert_config() {
  if [[ ! -f "${CERT_ENV_FILE}" ]]; then
    log "Creating ${CERT_ENV_FILE} from example."
    cp "${CERT_ENV_EXAMPLE}" "${CERT_ENV_FILE}"
  fi

  if [[ -z "${ENABLE_CERT_MANAGER}" ]]; then
    ENABLE_CERT_MANAGER="$(read_cert_env ENABLE_CERT_MANAGER)"
    ENABLE_CERT_MANAGER="${ENABLE_CERT_MANAGER:-false}"
  fi

  export CLUSTER_ISSUER
  CLUSTER_ISSUER="$(read_cert_env CLUSTER_ISSUER)"
  CLUSTER_ISSUER="${CLUSTER_ISSUER:-letsencrypt-prod-http01}"
}

check_cert_config() {
  if [[ "${SKIP_CONFIG_CHECK}" == "true" ]]; then
    return
  fi

  if [[ "${ENABLE_CERT_MANAGER}" == "true" ]]; then
    if ! "${CLI}" get clusterissuer "${CLUSTER_ISSUER}" >/dev/null 2>&1; then
      log "WARNING: ClusterIssuer '${CLUSTER_ISSUER}' not found."
      log "Verify with: ${CLI} get clusterissuer"
    fi
  fi
}

check_secrets() {
  if [[ "${SKIP_CONFIG_CHECK}" == "true" ]]; then
    return
  fi

  local warnings=0

  if grep -q 'changeme-gitea-db-password' "${SCRIPT_DIR}/base/postgres-secret.yaml"; then
    log "WARNING: postgres-secret.yaml still contains the placeholder POSTGRES_PASSWORD."
    warnings=$((warnings + 1))
  fi

  if grep -q 'changeme-gitea-secret-key' "${SCRIPT_DIR}/base/gitea-secret.yaml"; then
    log "WARNING: gitea-secret.yaml still contains the placeholder SECRET_KEY."
    warnings=$((warnings + 1))
  fi

  if grep -q 'changeme-gitea-admin-password' "${SCRIPT_DIR}/base/gitea-secret.yaml"; then
    log "WARNING: gitea-secret.yaml still contains the placeholder ADMIN_PASSWORD."
    warnings=$((warnings + 1))
  fi

  if [[ "${warnings}" -gt 0 ]]; then
    log "Edit secrets under deploy/base/ before production use, or pass --skip-config-check."
  fi
}

ensure_namespace() {
  if "${CLI}" get namespace "${NAMESPACE}" >/dev/null 2>&1; then
    log "Namespace '${NAMESPACE}' already exists"
  else
    log "Creating namespace '${NAMESPACE}'"
    "${CLI}" apply -f "${SCRIPT_DIR}/base/namespace.yaml"
  fi
}

ensure_serviceaccount() {
  if "${CLI}" get serviceaccount gitea -n "${NAMESPACE}" >/dev/null 2>&1; then
    log "ServiceAccount 'gitea' already exists"
  else
    log "Creating ServiceAccount 'gitea'"
    "${CLI}" apply -f "${SCRIPT_DIR}/base/gitea-serviceaccount.yaml" -n "${NAMESPACE}"
  fi
}

configure_openshift_scc() {
  log "Granting nonroot-v2 SCC to gitea service account"
  if ! "${CLI}" adm policy add-scc-to-user nonroot-v2 -z gitea -n "${NAMESPACE}" 2>/dev/null; then
    log "WARNING: Could not grant nonroot-v2 SCC. Gitea may fail to start."
    log "Run manually: oc adm policy add-scc-to-user nonroot-v2 -z gitea -n ${NAMESPACE}"
  fi
}

overlay_path() {
  echo "${SCRIPT_DIR}/overlays/${PLATFORM}"
}

apply_manifests() {
  local overlay
  overlay="$(overlay_path)"
  [[ -d "${overlay}" ]] || die "Overlay not found: ${overlay}"

  log "Removing legacy admin bootstrap job (if any)"
  "${CLI}" delete job gitea-admin-bootstrap -n "${NAMESPACE}" --ignore-not-found=true --wait=true

  log "Applying manifests from ${overlay}"
  "${CLI}" apply -k "${overlay}"
}

wait_for_rollout() {
  log "Waiting for PostgreSQL to become available (timeout: ${TIMEOUT})"
  "${CLI}" wait --for=condition=available "deployment/postgres" -n "${NAMESPACE}" --timeout="${TIMEOUT}"

  log "Waiting for Gitea to become available (timeout: ${TIMEOUT})"
  "${CLI}" wait --for=condition=available "deployment/gitea" -n "${NAMESPACE}" --timeout="${TIMEOUT}"
}

get_secret_value() {
  local key="$1"
  "${CLI}" get secret gitea-secret -n "${NAMESPACE}" \
    -o jsonpath="{.data.${key}}" | base64 -d
}

gitea_exec() {
  "${CLI}" exec "deployment/gitea" -n "${NAMESPACE}" -c gitea -- "$@"
}

bootstrap_admin() {
  local admin_user admin_password admin_email
  admin_user="$(get_secret_value ADMIN_USER)"
  admin_password="$(get_secret_value ADMIN_PASSWORD)"
  admin_email="$(get_secret_value ADMIN_EMAIL)"

  [[ -n "${admin_user}" ]] || die "ADMIN_USER is empty in gitea-secret"
  [[ -n "${admin_password}" ]] || die "ADMIN_PASSWORD is empty in gitea-secret"
  [[ -n "${admin_email}" ]] || die "ADMIN_EMAIL is empty in gitea-secret"

  log "Bootstrapping admin user '${admin_user}' via gitea pod exec"

  if gitea_exec gitea --config "${GITEA_CONFIG}" admin user list 2>/dev/null \
    | awk '{print $1}' | grep -qx "${admin_user}"; then
    log "Admin user '${admin_user}' exists, updating password"
    gitea_exec gitea --config "${GITEA_CONFIG}" admin user change-password \
      --username "${admin_user}" \
      --password "${admin_password}"
  else
    log "Creating admin user '${admin_user}'"
    gitea_exec gitea --config "${GITEA_CONFIG}" admin user create \
      --admin \
      --username "${admin_user}" \
      --password "${admin_password}" \
      --email "${admin_email}" \
      --must-change-password=false
  fi

  log "Admin bootstrap complete"
}

remove_cert_manager_config() {
  if [[ "${PLATFORM}" == "openshift" ]]; then
    if "${CLI}" get route gitea -n "${NAMESPACE}" >/dev/null 2>&1; then
      log "Removing cert-manager annotations from Route"
      "${CLI}" annotate route gitea -n "${NAMESPACE}" \
        cert-manager.io/issuer-kind- \
        cert-manager.io/issuer-name- \
        --overwrite 2>/dev/null || true
    fi
  else
    if "${CLI}" get ingress gitea -n "${NAMESPACE}" >/dev/null 2>&1; then
      log "Removing cert-manager TLS from Ingress"
      "${CLI}" annotate ingress gitea -n "${NAMESPACE}" \
        cert-manager.io/cluster-issuer- \
        --overwrite 2>/dev/null || true
      local host
      host="$(get_gitea_host)"
      "${CLI}" patch ingress gitea -n "${NAMESPACE}" --type=json \
        -p='[{"op":"remove","path":"/spec/tls"}]' 2>/dev/null || true
    fi
  fi
}

apply_cert_manager() {
  if [[ "${ENABLE_CERT_MANAGER}" != "true" ]]; then
    log "cert-manager TLS disabled (ENABLE_CERT_MANAGER=false)"
    remove_cert_manager_config
    return
  fi

  log "Enabling cert-manager TLS with ClusterIssuer '${CLUSTER_ISSUER}'"

  if [[ "${PLATFORM}" == "openshift" ]]; then
    "${CLI}" annotate route gitea -n "${NAMESPACE}" --overwrite \
      cert-manager.io/issuer-kind=ClusterIssuer \
      cert-manager.io/issuer-name="${CLUSTER_ISSUER}"
  else
    local host
    host="$(get_gitea_host)"
    [[ -n "${host}" ]] || die "Ingress host is required for cert-manager TLS"

    "${CLI}" annotate ingress gitea -n "${NAMESPACE}" --overwrite \
      cert-manager.io/cluster-issuer="${CLUSTER_ISSUER}"
    "${CLI}" patch ingress gitea -n "${NAMESPACE}" --type=merge \
      -p "{\"spec\":{\"tls\":[{\"hosts\":[\"${host}\"],\"secretName\":\"gitea-tls\"}]}}"
  fi
}

get_gitea_host() {
  if [[ "${PLATFORM}" == "openshift" ]]; then
    "${CLI}" get route gitea -n "${NAMESPACE}" -o jsonpath='{.spec.host}'
  else
    "${CLI}" get ingress gitea -n "${NAMESPACE}" -o jsonpath='{.spec.rules[0].host}'
  fi
}

sync_root_url() {
  local host
  host="$(get_gitea_host)"

  if [[ -z "${host}" ]]; then
    log "No external host detected yet; skipping ROOT_URL sync."
    return
  fi

  local configured_host
  configured_host="$(grep '^GITEA_HOST=' "${HOST_ENV_FILE}" | cut -d= -f2- || true)"

  if [[ -n "${configured_host}" && "${configured_host}" == "${host}" ]]; then
    log "ROOT_URL already matches host ${host}"
    return
  fi

  log "Syncing ROOT_URL to https://${host}/"
  "${CLI}" patch configmap gitea-host-config -n "${NAMESPACE}" \
    --type merge \
    -p "{\"data\":{\"GITEA_HOST\":\"${host}\",\"GITEA__server__ROOT_URL\":\"https://${host}/\"}}"
  "${CLI}" rollout restart "deployment/gitea" -n "${NAMESPACE}"
  "${CLI}" wait --for=condition=available "deployment/gitea" -n "${NAMESPACE}" --timeout="${TIMEOUT}"
}

print_summary() {
  local host
  host="$(get_gitea_host)"

  echo
  echo "Gitea deployment complete"
  echo "========================="
  echo "Platform:  ${PLATFORM}"
  echo "Namespace: ${NAMESPACE}"
  echo "CLI:       ${CLI}"

  if [[ -n "${host}" ]]; then
    echo "URL:       https://${host}/"
    echo "Health:    https://${host}/api/healthz"
  else
    echo "URL:       (no external host assigned yet)"
  fi

  echo
  echo "Admin credentials (from deploy/base/gitea-secret.yaml):"
  echo "  Username: giteaadmin (unless ADMIN_USER was changed)"
  echo "  Password: value of ADMIN_PASSWORD in gitea-secret.yaml"
  echo
  echo "TLS:       cert-manager ${ENABLE_CERT_MANAGER}"
  if [[ "${ENABLE_CERT_MANAGER}" == "true" ]]; then
    echo "  Issuer:  ${CLUSTER_ISSUER}"
    echo "  Check:   ${CLI} get certificate -n ${NAMESPACE}"
  fi
  echo
  echo "Useful commands:"
  echo "  ${CLI} get pods,pvc,route,ingress -n ${NAMESPACE}"
  echo "  ${CLI} exec -n ${NAMESPACE} deployment/gitea -- gitea --config ${GITEA_CONFIG} admin user list"
  echo "  ${CLI} logs -n ${NAMESPACE} deployment/gitea -f"
}

main() {
  detect_platform
  select_cli
  log "Using platform: ${PLATFORM} (${CLI})"

  ensure_host_config
  ensure_cert_config
  check_secrets
  check_cert_config
  ensure_namespace
  if [[ "${PLATFORM}" == "openshift" ]]; then
    ensure_serviceaccount
    configure_openshift_scc
  fi
  apply_manifests
  wait_for_rollout
  bootstrap_admin
  apply_cert_manager
  sync_root_url
  print_summary
}

main "$@"
