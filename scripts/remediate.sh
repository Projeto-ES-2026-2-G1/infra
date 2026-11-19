#!/usr/bin/env bash
# scripts/remediate.sh — resposta automatizada allowlistada a alertas (issue infra#2).
# Uso: --list | --plan <ALERT> | <ALERT> --yes
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '[remediate] %s\n' "$*"; }
die() { printf '[remediate] erro: %s\n' "$*" >&2; exit 1; }

# Descoberta de KUBECTL conforme scripts/deploy.sh:14-23.
if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null 2>&1; then
    KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then
    KUBECTL="k3s kubectl"
  else
    die "kubectl não encontrado (instale kubectl ou rode na VM com K3s)"
  fi
fi

usage() {
  printf 'uso: %s --list\n' "$0"
  printf '       %s --plan <ALERT>\n' "$0"
  printf '       %s <ALERT> --yes\n' "$0"
  printf '\nALERT suportados:\n' >&2
  printf '  TargetDown/<deploy|ds>/<name>\n' >&2
  printf '  CertificateExpired/<ns>/<name> | CertificateWillExpire/<ns>/<name>\n' >&2
  printf '  DiskPressure | NodeDiskPressure | PVCAlmostFull | DiskFull\n' >&2
  printf '  BackendRestartNeeded\n' >&2
  printf '\nRecusados: PostgresUnavailable, ações destrutivas, workloads fora de observability.\n' >&2
}

LIST=false
PLAN=false
ALERT=""
YES=false

while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=true ;;
    --plan)
      PLAN=true
      shift
      if [ $# -eq 0 ]; then
        usage >&2
        exit 2
      fi
      ALERT="$1"
      ;;
    --yes) YES=true ;;
    -h|--help) usage; exit 0 ;;
    -*)
      printf '[remediate] erro: opção desconhecida: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -z "$ALERT" ]; then
        ALERT="$1"
      else
        printf '[remediate] erro: alerta duplicado: %s\n' "$1" >&2
        usage >&2
        exit 2
      fi
      ;;
  esac
  shift
done

if $LIST; then
  cat <<'EOF'
[remediate] matriz alerta → ação (allowlist estrita):

Alerta                    Ação             Detalhe
------------------------- ---------------- --------------------------------------------------
TargetDown/<kind>/<name>  target-restart   rollout restart de deploy|ds no namespace observability
CertificateExpired/<...>  cert-reissue     delete do leaf Certificate; nunca ClusterIssuer/root
DiskPressure              disk-report      somente leitura: df, pvc, eventos
BackendRestartNeeded      backend-restart  NÃO executa — apenas orientação de procedimento
PostgresUnavailable       RECUSADO         ação destrutiva; exige intervenção manual
EOF
  exit 0
fi

if [ -z "$ALERT" ]; then
  usage >&2
  exit 2
fi

resolve_alert() {
  local alert="$1"
  case "$alert" in
    TargetDown/*)
      local rest kind name
      rest="${alert#TargetDown/}"
      kind="${rest%%/*}"
      name="${rest#*/}"
      if [ -z "$kind" ] || [ -z "$name" ] || [ "$name" = "$rest" ] || [ "$name" != "${name%%/*}" ]; then
        die "formato esperado: TargetDown/<deploy|ds>/<name>"
      fi
      printf 'target-restart\tobservability\t%s/%s\n' "$kind" "$name"
      ;;
    CertificateExpired/*|CertificateWillExpire/*)
      local rest ns name
      rest="${alert#*/}"
      ns="${rest%%/*}"
      name="${rest#*/}"
      if [ -z "$ns" ] || [ -z "$name" ] || [ "$name" = "$rest" ]; then
        die "formato esperado: <Alerta>/<ns>/<name>"
      fi
      printf 'cert-reissue\t%s\t%s\n' "$ns" "$name"
      ;;
    DiskPressure|NodeDiskPressure|PVCAlmostFull|DiskFull)
      printf 'disk-report\t-\t-\n'
      ;;
    BackendRestartNeeded)
      printf 'backend-restart\t-\t-\n'
      ;;
    PostgresUnavailable)
      die "PostgresUnavailable: ação destrutiva — recusada (intervenção manual obrigatória)"
      ;;
    *)
      die "alerta não allowlistado: $alert"
      ;;
  esac
}

run_target_restart() {
  local ns="$1" resource="$2"
  local kind name
  kind="${resource%%/*}"
  name="${resource#*/}"
  log "guarda mínima: namespace=$ns workload=$resource"
  if [ "$ns" != "observability" ]; then
    die "target-restart recusado: só é permitido no namespace observability (recebido $ns)"
  fi
  if [ "$kind" != "deploy" ] && [ "$kind" != "ds" ]; then
    die "target-restart recusado: workload deve ser deploy|ds (recebido $kind)"
  fi
  if [ -z "$name" ] || [ "$name" = "$resource" ]; then
    die "target-restart recusado: nome ausente"
  fi
  log "recuperação: rollout restart de $resource no namespace $ns"
  printf '%s\n' "$KUBECTL -n $ns rollout restart $resource"
  if $YES; then
    $KUBECTL -n "$ns" rollout restart "$resource"
  fi
}

run_cert_reissue() {
  local ns="$1" name="$2"
  log "guarda mínima: namespace=$ns certificate=$name"
  if [ -z "$ns" ] || [ -z "$name" ]; then
    die "cert-reissue recusado: namespace/nome ausente"
  fi
  case "$ns" in
    clusterissuer|cluster-issuer|clusterissuers)
      die "cert-reissue recusado: nunca delete ClusterIssuer/root ($ns/$name)"
      ;;
  esac
  case "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" in
    *root*|*ca*|*clusterissuer*|*cluster-issuer*)
      die "cert-reissue recusado: nunca delete certificado root/CA/ClusterIssuer ($name)"
      ;;
  esac
  log "recuperação: delete do Certificate $ns/$name para forçar reemissão"
  printf '%s\n' "$KUBECTL -n $ns delete certificate $name"
  if $YES; then
    $KUBECTL -n "$ns" delete certificate "$name"
  fi
}

run_disk_report() {
  log "ação somente leitura: coletando diagnóstico de disco"
  printf '%s\n' "df -h"
  printf '%s\n' "$KUBECTL get nodes -o custom-columns=NAME:.metadata.name --no-headers"
  printf '%s\n' "$KUBECTL get pvc -A"
  printf '%s\n' "$KUBECTL get events -A --field-selector reason=FailedBinding,reason=FailedMount,reason=DiskPressure"
  if $YES; then
    log "uso de disco local:"
    df -h || true
    log "relatório de nós:"
    $KUBECTL get nodes -o custom-columns=NAME:.metadata.name --no-headers
    log "relatório de PVCs:"
    $KUBECTL get pvc -A
    log "eventos relevantes:"
    $KUBECTL get events -A --field-selector reason=FailedBinding,reason=FailedMount,reason=DiskPressure || true
  fi
}

run_backend_restart() {
  log "backend-restart: NÃO executa nada"
  cat <<'EOF'
[remediate] orientação para BackendRestartNeeded:

1. Verifique se o backend usa strategy Recreate ou tem 1 réplica:
     kubectl -n <ns> get deploy/<backend> -o jsonpath='{.spec.strategy.type}'
     kubectl -n <ns> get deploy/<backend> -o jsonpath='{.spec.replicas}'
2. Se sim, um restart cego adiciona downtime. Escalone réplicas antes:
     kubectl -n <ns> scale deploy/<backend> --replicas=2
3. Após rollout estável, faça o restart controlado:
     kubectl -n <ns> rollout restart deploy/<backend>
4. Valide healthcheck/passos de rollback antes de reduzir réplicas.
EOF
}

main() {
  local action ns resource resolved
  resolved="$(resolve_alert "$ALERT")" || exit $?
  # shellcheck disable=SC2162
  read action ns resource <<< "$resolved"
  log "alerta=$ALERT ação=$action"
  case "$action" in
    target-restart) run_target_restart "$ns" "$resource" ;;
    cert-reissue) run_cert_reissue "$ns" "$resource" ;;
    disk-report) run_disk_report ;;
    backend-restart) run_backend_restart ;;
    *) die "ação não allowlistada: $action" ;;
  esac
  if $YES; then
    log "ok: ação $action executada"
  else
    log "ok: plano exibido (dry-run; use --yes para executar)"
  fi
}

main
