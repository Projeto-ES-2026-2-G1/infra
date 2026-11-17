#!/usr/bin/env bash
# Instala o cert-manager (manifesto estático) e a CA interna (k8s/tls). Idempotente.
# Roda na VM (ou com kubectl remoto via KUBECTL). Rodar DEPOIS de provision/bootstrap.sh.
set -euo pipefail

CERT_MANAGER_VERSION="v1.21.3"

log() { printf '[cert-manager] %s\n' "$*"; }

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

# Sob sudo, kubectl procuraria /root/.kube/config; o kubeconfig do K3s cobre o caso.
if [ -z "${KUBECONFIG:-}" ] && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

log "instalando cert-manager $CERT_MANAGER_VERSION (manifesto estático — kubectl apply é idempotente)"
$KUBECTL apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml"

log "aguardando rollout do cert-manager-webhook"
$KUBECTL -n cert-manager rollout status deploy/cert-manager-webhook --timeout=180s
# O webhook valida o apply -k via ValidatingWebhookConfiguration, cujo cert é
# injetado pelo cainjector — sem esperar, o próximo apply pode falhar cedo.
$KUBECTL -n cert-manager wait --for=condition=Available deploy/cert-manager-cainjector --timeout=180s
$KUBECTL wait --for=condition=Established --timeout=60s \
  crd/certificates.cert-manager.io crd/clusterissuers.cert-manager.io

log "aplicando CA interna (root + ClusterIssuer)"
$KUBECTL kustomize "$ROOT/k8s/tls" >/dev/null
# Retry curto: cobre a janela residual entre webhook Available e a injeção do caBundle.
APPLY_OK=0
for _ in 1 2 3 4 5; do
  if $KUBECTL apply -k "$ROOT/k8s/tls"; then APPLY_OK=1; break; fi
  log "apply falhou (webhook ainda não servindo?) — nova tentativa em 5s"
  sleep 5
done
[ "$APPLY_OK" = "1" ] || { printf '[cert-manager] erro: apply de k8s/tls falhou após 5 tentativas\n' >&2; exit 1; }

log "aguardando root CA"
$KUBECTL wait --for=condition=Ready certificate/simplimei-root-ca -n cert-manager --timeout=120s
log "aguardando ClusterIssuer"
$KUBECTL wait --for=condition=Ready clusterissuer/simplimei-ca --timeout=60s

log "ok: cert-manager $CERT_MANAGER_VERSION + CA 'simplimei-ca' operantes (ver runbook §TLS/HTTPS)"
