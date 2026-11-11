#!/usr/bin/env bash
set -euo pipefail

# Move para o diretório infra/ (pai de scripts/) para manter os caminhos relativos estáveis
cd "$(dirname "$0")/.."

EXPECTED_CONTEXT="${EXPECTED_CONTEXT:=kind-dev}"
CURRENT_CONTEXT="$(kubectl config current-context)"
if [[ "${CURRENT_CONTEXT}" != "${EXPECTED_CONTEXT}" ]]; then
  echo "Erro: contexto kubectl atual é '${CURRENT_CONTEXT}', mas era esperado '${EXPECTED_CONTEXT}'." >&2
  echo "Use: kubectl config use-context ${EXPECTED_CONTEXT}" >&2
  exit 1
fi

IMAGE_OVERLAY="ghcr.io/projeto-es-2026-2-g1/backend:dev"
BACKEND_DIR="../backend"

KUBECTL=(kubectl --context "${EXPECTED_CONTEXT}")

echo "=== [validate-i9] provision namespace ==="
"${KUBECTL[@]}" create namespace backend-dev --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -

echo "=== [validate-i9] provision secret backend-db ==="
if [[ -z "${DB_URL:-}" || -z "${DB_USER:-}" || -z "${DB_PASS:-}" ]]; then
  echo "Erro: defina DB_URL (jdbc:postgresql://<host-alcançável-no-cluster>:5432/<db>), DB_USER e DB_PASS." >&2
  echo "Com a I10 aplicada, o banco in-cluster é jdbc:postgresql://postgres:5432/projeto_es." >&2
  exit 1
fi
"${KUBECTL[@]}" -n backend-dev create secret generic backend-db \
  --from-literal=url="${DB_URL}" \
  --from-literal=username="${DB_USER}" \
  --from-literal=password="${DB_PASS}" \
  --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -

echo "=== [validate-i9] build/local image ==="
if [[ -f "${BACKEND_DIR}/Dockerfile" ]]; then
  docker build -t "${IMAGE_OVERLAY}" "${BACKEND_DIR}"
else
  echo "Aviso: Dockerfile não encontrado em ${BACKEND_DIR} (pode vir da PR#36). Usando imagem já existente ${IMAGE_OVERLAY}."
  docker pull "${IMAGE_OVERLAY}" || true
fi

echo "=== [validate-i9] import image to local cluster (best-effort) ==="
if ! kind load docker-image "${IMAGE_OVERLAY}" --name "${EXPECTED_CONTEXT#kind-}" 2>/dev/null; then
  if ! k3d image import "${IMAGE_OVERLAY}" -c "${EXPECTED_CONTEXT}" 2>/dev/null; then
    echo "Aviso: falha ao importar a imagem para o cluster; o rollout pode falhar com ImagePullBackOff." >&2
  fi
fi

echo "=== [validate-i9] apply dev overlay ==="
"${KUBECTL[@]}" apply -k k8s/overlays/dev

echo "=== [validate-i9] wait for rollout ==="
"${KUBECTL[@]}" -n backend-dev rollout status deploy/backend --timeout=120s

echo "=== [validate-i9] health check via port-forward ==="
# Porta local aleatória evita colisão com um serviço já escutando em 8080.
"${KUBECTL[@]}" -n backend-dev port-forward svc/backend :8080 > /tmp/opencode/pf-i9.log 2>&1 &
PF_PID=$!
trap 'kill "${PF_PID}" 2>/dev/null || true; wait "${PF_PID}" 2>/dev/null || true' EXIT

PF_LOCAL=""
for _ in {1..15}; do
  PF_LOCAL="$(grep -oE '127\.0\.0\.1:[0-9]+' /tmp/opencode/pf-i9.log 2>/dev/null | head -1 | cut -d: -f2)"
  [[ -n "${PF_LOCAL}" ]] && break
  sleep 1
done
if [[ -z "${PF_LOCAL}" ]]; then
  echo "Erro: port-forward não estabeleceu o túnel (ver /tmp/opencode/pf-i9.log)." >&2
  exit 1
fi

curl -sS --fail --max-time 10 "http://127.0.0.1:${PF_LOCAL}/api/health" || {
  echo "Erro: health check falhou via port-forward (porta ${PF_LOCAL})." >&2
  exit 1
}

echo "=== [validate-i9] concluído ==="
