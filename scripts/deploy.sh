#!/usr/bin/env bash
# Deploy da aplicação (Kustomize embutido no kubectl). Uso: scripts/deploy.sh [local|lab|prod]
set -euo pipefail

ENV_NAME="${1:-${ENV:-prod}}"
case "$ENV_NAME" in
  local|lab|prod) ;;
  *) printf 'uso: %s [local|lab|prod] (ou ENV=local|lab|prod %s)\n' "$0" "$0" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVERLAY="$ROOT/k8s/overlays/$ENV_NAME"

if [ -z "${KUBECONFIG:-}" ] && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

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

printf '[deploy] validando overlay %s\n' "$ENV_NAME"
$KUBECTL kustomize "$OVERLAY" >/dev/null

# prod declara o perfil Spring no overlay (issue #74): um patch sem alvo
# correspondente é ignorado em silêncio pelo kustomize, então valide o render.
if [ "$ENV_NAME" = "prod" ] && ! $KUBECTL kustomize "$OVERLAY" | grep -A1 'name: SPRING_PROFILES_ACTIVE' | grep -q 'value: prod'; then
  printf 'erro: overlay prod sem SPRING_PROFILES_ACTIVE=prod no container backend\n' >&2
  exit 1
fi

if ! $KUBECTL get namespace simplimei >/dev/null 2>&1; then
  printf 'erro: namespace "simplimei" não existe. Crie com:\n  %s create namespace simplimei\n' "$KUBECTL" >&2
  exit 1
fi

if ! $KUBECTL -n simplimei get secret simplimei-backend >/dev/null 2>&1; then
  printf 'erro: secret "simplimei-backend" não existe. Crie com:\n  %s -n simplimei create secret generic simplimei-backend --from-env-file=<arquivo.env>\n' "$KUBECTL" >&2
  exit 1
fi

if [ "$ENV_NAME" = "prod" ] && ! $KUBECTL -n simplimei get secret ghcr-pull >/dev/null 2>&1; then
  printf 'erro: secret "ghcr-pull" não encontrado no namespace simplimei (crie o pull secret do GHCR — ver docs/runbook.md §Deploy)\n' >&2
  exit 1
fi

# prod exige a CA interna instalada antes: sem o ClusterIssuer, o ingress sobe
# sem Certificate e o Traefik serve o cert default self-signed (HTTPS quebra silenciosamente).
if [ "$ENV_NAME" = "prod" ] && ! $KUBECTL get clusterissuer simplimei-ca >/dev/null 2>&1; then
  printf 'erro: ClusterIssuer "simplimei-ca" não existe — rode provision/cert-manager.sh antes do deploy\n' >&2
  exit 1
fi

printf '[deploy] aplicando overlay %s\n' "$ENV_NAME"
$KUBECTL apply -k "$OVERLAY"

printf '[deploy] aguardando rollout\n'
$KUBECTL -n simplimei rollout status statefulset/postgres --timeout=180s
$KUBECTL -n simplimei rollout status deploy/backend --timeout=180s

printf '[deploy] ok: backend pronto no namespace simplimei (overlay %s)\n' "$ENV_NAME"
