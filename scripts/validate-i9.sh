#!/usr/bin/env bash
set -euo pipefail

# Move para o diretório infra/ (pai de scripts/) para manter os caminhos relativos estáveis
cd "$(dirname "$0")/.."

IMAGE_LOCAL="backend:local"
IMAGE_FALLBACK="ghcr.io/projeto-es-2026-2-g1/backend:dev"
BACKEND_DIR="../backend"

echo "=== [validate-i9] build/local image ==="
if [[ -f "${BACKEND_DIR}/Dockerfile" ]]; then
  docker build -t "${IMAGE_LOCAL}" "${BACKEND_DIR}"
else
  echo "Aviso: Dockerfile não encontrado em ${BACKEND_DIR} (pode vir da PR#36). Usando fallback ${IMAGE_FALLBACK}."
  docker pull "${IMAGE_FALLBACK}" || true
  docker tag "${IMAGE_FALLBACK}" "${IMAGE_LOCAL}" || true
fi

echo "=== [validate-i9] import image to local cluster (best-effort) ==="
kind load docker-image "${IMAGE_LOCAL}" || \
  k3d image import "${IMAGE_LOCAL}" -c dev || \
  true

echo "=== [validate-i9] apply dev overlay ==="
kubectl apply -k k8s/overlays/dev

echo "=== [validate-i9] wait for rollout ==="
kubectl -n backend-dev rollout status deploy/backend || true

echo "=== [validate-i9] health check (best-effort) ==="
# Tenta obter o IP/localhost exposto pelo Service; não falha se não houver cluster.
curl -sS --max-time 10 "http://localhost:8080/api/health" || \
  curl -sS --max-time 10 "http://backend.dev.local/api/health" || \
  echo "Health check indisponível (sem cluster/port-forward)."

echo "=== [validate-i9] concluído ==="
