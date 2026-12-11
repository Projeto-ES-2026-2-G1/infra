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
# uma vez, apenas no documento Deployment/backend do namespace simplimei do
# render, dentro do container `backend`, com valor simples `prod`. O parser
# acompanha as fronteiras de documento (`---`/início), captura o `kind:`
# (indentação 0) e o primeiro `name:` e o primeiro `namespace:` com
# indentação 2 do documento (metadata.name/namespace), e só processa
# containers/env quando kind==Deployment && name==backend &&
# namespace==simplimei — assim um literal embutido num ConfigMap com um falso
# container backend não satisfaz o guard. Tradeoff (fail-closed, por design):
# renders/overlays que omitam `namespace:` no Deployment/backend falham; o
# overlay prod define `namespace: simplimei`, então o render real é aceito,
# mas um render sem namespace é rejeitado em vez de aceito. Assume-se que
# metadata precede spec na saída do kustomize; a
# entrada é sempre a saída de `kubectl kustomize` por construção, mas dois
# formatos de indentação são aceitos: (a) saída do kustomize, com `- env:`
# alinhado ao item do container (containers: em N, itens de env em N+2, chaves
# em N+4 e `name:` do container em N+2) e (b) YAML escrito à mão, com
# `- name: backend` em N+2, chaves em N+4, `env:` em N+4, itens de env em N+6
# e chaves em N+8. A indentação é interpretada relativamente ao bloco.
if [ "$ENV_NAME" = "prod" ] && ! $KUBECTL kustomize "$OVERLAY" | awk '
  function reset_container() {
    container_name = ""; container_has_spring = 0; container_spring_value = ""; pending_spring = 0
    in_env = 0; env_key_indent = -1; env_dash_indent = -1
  }
  function finalize() {
    if (container_name == "backend" && container_has_spring && container_spring_value == "prod") spring_ok = 1
    reset_container(); item_indent = -1
  }
  function start_container(ind) {
    finalize(); item_indent = ind
    rest = line
    sub(/^[[:space:]]*-[[:space:]]*/, "", rest)
    if (rest ~ /^name:[[:space:]]/) {
      sub(/^name:[[:space:]]*/, "", rest); gsub(/[[:space:]]+$/, "", rest); container_name = rest
    } else if (rest ~ /^env:[[:space:]]*$/) {
      in_env = 1; env_key_indent = ind + 2
    }
  }
  function env_item() {
    pending_spring = 0
    rest = line
    sub(/^[[:space:]]*-[[:space:]]*/, "", rest)
    if (rest ~ /^name:[[:space:]]/) {
      sub(/^name:[[:space:]]*/, "", rest); gsub(/[[:space:]]+$/, "", rest)
      if (rest == "SPRING_PROFILES_ACTIVE") { pending_spring = 1; container_has_spring = 1; spring_count++ }
    }
  }
  { line = $0 }
  line ~ /^---([[:space:]]|$)/ {
    finalize(); doc_kind = ""; doc_name = ""; doc_name_seen = 0; doc_namespace = ""; doc_namespace_seen = 0; in_containers = 0; next
  }
  line ~ /^kind:[[:space:]]/ {
    doc_kind = line; sub(/^kind:[[:space:]]*/, "", doc_kind); gsub(/[[:space:]]+$/, "", doc_kind)
  }
  !doc_name_seen && line ~ /^  name:[[:space:]]/ {
    doc_name = line; sub(/^[[:space:]]*name:[[:space:]]*/, "", doc_name); gsub(/[[:space:]]+$/, "", doc_name); doc_name_seen = 1
  }
  !doc_namespace_seen && line ~ /^  namespace:[[:space:]]/ {
    doc_namespace = line; sub(/^[[:space:]]*namespace:[[:space:]]*/, "", doc_namespace); gsub(/[[:space:]]+$/, "", doc_namespace); doc_namespace_seen = 1
  }
  !in_containers {
    if (line ~ /^[[:space:]]*containers:[[:space:]]*$/ && doc_kind == "Deployment" && doc_name == "backend" && doc_namespace == "simplimei") {
      finalize(); match(line, /^ */); containers_indent = RLENGTH; in_containers = 1
    }
    next
  }
  line ~ /^[[:space:]]*$/ { next }
  {
    match(line, /^ */); indent = RLENGTH
    if (indent < containers_indent) { finalize(); in_containers = 0; next }
    if (indent == containers_indent) {
      if (substr(line, indent + 1, 1) == "-") start_container(indent)
      else { finalize(); in_containers = 0 }
      next
    }
    if (in_env) {
      if (env_dash_indent < 0) {
        if (indent == env_key_indent && substr(line, indent + 1, 1) == "-") { env_dash_indent = indent; env_item(); next }
        else if (indent == env_key_indent + 2 && substr(line, indent + 1, 1) == "-") { env_dash_indent = indent; env_item(); next }
        else if (indent <= env_key_indent) { in_env = 0 }
        else { next }
      }
      if (in_env && indent == env_dash_indent) {
        if (substr(line, indent + 1, 1) != "-") { in_env = 0 }
        else { env_item(); next }
      } else if (in_env && indent == env_dash_indent + 2) {
        if (pending_spring && line ~ /^[[:space:]]*value:[[:space:]]/) {
          value = line
          sub(/^[[:space:]]*value:[[:space:]]*/, "", value); gsub(/[[:space:]]+$/, "", value)
          if (value == "prod") container_spring_value = "prod"
        }
        pending_spring = 0
        next
      } else if (in_env && indent > env_dash_indent + 2) { next }
      else if (in_env) { in_env = 0 }
    }
    if (indent == containers_indent + 2 && substr(line, indent + 1, 1) == "-" \
        && (item_indent == containers_indent + 2 || item_indent < 0)) {
      start_container(indent); next
    }
    if (item_indent >= 0 && indent == item_indent + 2) {
      if (line ~ /^[[:space:]]*name:[[:space:]]/) {
        name = line
        sub(/^[[:space:]]*name:[[:space:]]*/, "", name); gsub(/[[:space:]]+$/, "", name); container_name = name
      } else if (line ~ /^[[:space:]]*env:[[:space:]]*$/) {
        in_env = 1; env_key_indent = indent
      }
      next
    }
    next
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
