#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE="gitea"
PLATFORM=""
KEEP_DATA=false
DELETE_NAMESPACE=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Remove a Gitea deployment from OpenShift or Kubernetes.

Options:
  -p, --platform PLATFORM   Target platform: openshift or kubernetes
                            (default: auto-detect from oc/kubectl)
  --keep-data               Keep PersistentVolumeClaims (postgres-data, gitea-data)
  --delete-namespace        Delete the namespace after removing resources
  --yes                     Skip confirmation prompt
  --help                    Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") --platform openshift --keep-data
  $(basename "$0") --platform kubernetes --delete-namespace --yes
EOF
}

log() {
  printf '[uninstall] %s\n' "$*"
}

die() {
  printf '[uninstall] ERROR: %s\n' "$*" >&2
  exit 1
}

ASSUME_YES=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--platform)
      PLATFORM="$2"
      shift 2
      ;;
    --keep-data)
      KEEP_DATA=true
      shift
      ;;
    --delete-namespace)
      DELETE_NAMESPACE=true
      shift
      ;;
    --yes)
      ASSUME_YES=true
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

overlay_path() {
  echo "${SCRIPT_DIR}/overlays/${PLATFORM}"
}

confirm_uninstall() {
  if [[ "${ASSUME_YES}" == "true" ]]; then
    return
  fi

  echo "This will remove the Gitea deployment from namespace '${NAMESPACE}'."
  if [[ "${KEEP_DATA}" == "true" ]]; then
    echo "PersistentVolumeClaims will be kept."
  else
    echo "PersistentVolumeClaims will be deleted."
  fi
  if [[ "${DELETE_NAMESPACE}" == "true" ]]; then
    echo "The namespace will also be deleted."
  fi

  read -r -p "Continue? [y/N] " reply
  case "${reply}" in
    y|Y|yes|YES) ;;
    *) log "Aborted."; exit 0 ;;
  esac
}

delete_with_kustomize() {
  local overlay
  overlay="$(overlay_path)"
  [[ -d "${overlay}" ]] || die "Overlay not found: ${overlay}"

  log "Deleting resources from ${overlay}"
  "${CLI}" delete -k "${overlay}" --ignore-not-found=true --wait=true
}

delete_keep_data() {
  log "Deleting workloads and configuration (keeping PVCs)"

  local resources=(
    "deployment/gitea"
    "deployment/postgres"
    "service/gitea-http"
    "service/postgres"
    "configmap/gitea-config"
    "configmap/gitea-host-config"
    "configmap/gitea-cert-config"
    "secret/postgres-secret"
    "secret/gitea-secret"
  )

  if [[ "${PLATFORM}" == "openshift" ]]; then
    resources+=("route/gitea")
  else
    resources+=("ingress/gitea")
  fi

  "${CLI}" delete -n "${NAMESPACE}" "${resources[@]}" --ignore-not-found=true --wait=true
}

delete_namespace() {
  log "Deleting namespace ${NAMESPACE}"
  "${CLI}" delete namespace "${NAMESPACE}" --ignore-not-found=true --wait=true
}

main() {
  detect_platform
  select_cli
  log "Using platform: ${PLATFORM} (${CLI})"

  confirm_uninstall

  if [[ "${KEEP_DATA}" == "true" ]]; then
    delete_keep_data
  else
    delete_with_kustomize
  fi

  if [[ "${DELETE_NAMESPACE}" == "true" ]]; then
    delete_namespace
  fi

  log "Uninstall complete."
}

main "$@"
