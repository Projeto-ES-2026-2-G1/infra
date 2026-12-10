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
# O guard falha-fechado (pipefail) e exige SPRING_PROFILES_ACTIVE exatamente
# uma vez em todo o render, dentro do container `backend`, com valor `prod`.
if [ "$ENV_NAME" = "prod" ] && ! $KUBECTL kustomize "$OVERLAY" | awk '
  function finalize() {
    if (container_name == "backend" && container_has_spring && container_spring_value == "prod") spring_ok = 1
    container_name = ""; container_has_spring = 0; container_spring_value = ""; pending_spring = 0
  }
  { line = $0 }
  line ~ /^[[:space:]]*containers:[[:space:]]*$/ {
    finalize(); match(line, /^ */); containers_indent = RLENGTH; in_containers = 1; next
  }
  !in_containers { next }
  line ~ /^[[:space:]]*$/ { next }
  {
    match(line, /^ */); indent = RLENGTH
    if (indent < containers_indent) { finalize(); in_containers = 0; next }
    if (indent == containers_indent) {
      if (substr(line, containers_indent + 1, 1) == "-") { finalize(); next }
      finalize(); in_containers = 0; next
    }
    if (indent == containers_indent + 2) {
      if (substr(line, containers_indent + 3, 1) == "-") {
        name = line
        sub(/^[[:space:]]*-[[:space:]]*name:[[:space:]]*/, "", name)
        gsub(/[[:space:]]+$/, "", name)
        pending_spring = (name == "SPRING_PROFILES_ACTIVE")
        if (pending_spring) { container_has_spring = 1; spring_count++ }
      } else {
        if (line ~ /^[[:space:]]*name:[[:space:]]/) {
          name = line
          sub(/^[[:space:]]*name:[[:space:]]*/, "", name)
          gsub(/[[:space:]]+$/, "", name)
          container_name = name
        }
        pending_spring = 0
      }
      next
    }
    if (indent == containers_indent + 4 && pending_spring) {
      value = line
      sub(/^[[:space:]]*value:[[:space:]]*/, "", value)
      gsub(/[[:space:]]+$/, "", value)
      if (value == "prod") container_spring_value = "prod"
      pending_spring = 0
    }
  }
  END { finalize(); exit !(spring_count == 1 && spring_ok == 1) }
'; then
  printf 'erro: overlay prod sem SPRING_PROFILES_ACTIVE=prod (exatamente uma vez) no container backend\n' >&2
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
