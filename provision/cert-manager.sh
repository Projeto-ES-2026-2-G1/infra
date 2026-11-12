#!/usr/bin/env bash
# Instala o cert-manager (manifesto estático) e a CA interna (k8s/tls). Idempotente.
# Roda como root na VM (ou com kubectl remoto via KUBECTL). Rodar DEPOIS de provision/bootstrap.sh.
set -euo pipefail

CERT_MANAGER_VERSION="v1.21.3"

log() { printf '[cert-manager] %s\n' "$*"; }
die() { printf '[cert-manager] erro: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "rode como root (sudo $0)"

# Mesmo padrão de scripts/deploy.sh: KUBECTL env > kubectl > k3s kubectl
if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null 2>&1; then
    KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then
    KUBECTL="k3s kubectl"
  else
    printf 'erro: kubectl não encontrado (instale kubectl ou rode na VM com K3s)\n' >&2
    exit 1
  fi
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

[ -d "$ROOT/k8s/tls" ] || die "diretório $ROOT/k8s/tls não existe (CA interna ainda não adicionada ao repo)"

log "instalando cert-manager $CERT_MANAGER_VERSION (manifesto estático — kubectl apply é idempotente)"
$KUBECTL apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml"

log "aguardando rollout do cert-manager-webhook"
$KUBECTL -n cert-manager rollout status deploy/cert-manager-webhook --timeout=180s

log "aplicando CA interna (root + ClusterIssuer)"
$KUBECTL apply -k "$ROOT/k8s/tls"

log "aguardando root CA"
$KUBECTL wait --for=condition=Ready certificate/simplimei-root-ca -n cert-manager --timeout=120s
log "aguardando ClusterIssuer"
$KUBECTL wait --for=condition=Ready clusterissuer/simplimei-ca --timeout=60s

log "ok: cert-manager $CERT_MANAGER_VERSION + CA 'simplimei-ca' operantes"
log "para distribuir a root ao time (confiança do cliente):"
log "  $KUBECTL -n cert-manager get secret simplimei-root-ca -o jsonpath='{.data.ca\\.crt}' | base64 -d > simplimei-root-ca.crt"
