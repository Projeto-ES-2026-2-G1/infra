#!/usr/bin/env bash
# scripts/remediate.sh — resposta manual allowlistada a alertas (issue infra#2).
# Uso: target-restart <job> [--yes] | cert-reissue <ns>/<name> [--yes] (sem --yes = dry-run).
# Nenhuma automação invoca este script; matriz alerta→ação: docs/auto-remediation.md.
set -euo pipefail

NS="observability"
log() { printf '[remediate] %s\n' "$*"; }
die() { printf '[remediate] erro: %s\n' "$*" >&2; exit 1; }

# Sob sudo/root, kubectl procuraria /root/.kube/config; o kubeconfig do K3s cobre o caso.
if [ -z "${KUBECONFIG:-}" ] && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi
# Mesmo padrão de scripts/deploy.sh: KUBECTL env > kubectl > k3s kubectl.
if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null 2>&1; then KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then KUBECTL="k3s kubectl"
  else die "kubectl não encontrado (instale kubectl ou rode na VM com K3s)"; fi
fi

# Nome de recurso Kubernetes (RFC 1123 subdomain); barra `-` inicial, que o kubectl
# interpretaria como flag (ex.: delete certificate --all).
valid_k8s_name() {
  local n="$1"
  [ -n "$n" ] && [ "${#n}" -le 253 ] &&
    [[ "$n" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]
}

usage() {
  printf 'uso: %s target-restart <job> [--yes]\n' "$0" >&2
  printf '     %s cert-reissue <ns>/<name> [--yes]\n' "$0" >&2
  printf 'jobs: node-exporter, kube-state-metrics, prometheus, alertmanager; cert: leaf em simplimei|observability\n' >&2
}

run_target_restart() {
  local job="$1" kind
  valid_k8s_name "$job" || die "target-restart recusado: job inválido ($job)"
  # TargetDown vem de up{job=...}: o operador informa o job, o script resolve o kind.
  case "$job" in
    node-exporter) kind="ds" ;;
    kube-state-metrics|prometheus|alertmanager) kind="deploy" ;;
    *) die "job não allowlistado: $job (use node-exporter|kube-state-metrics|prometheus|alertmanager)" ;;
  esac
  log "recuperação: rollout restart de $kind/$job no namespace $NS"
  printf '%s\n' "$KUBECTL -n $NS rollout restart -- $kind/$job"
  if $YES; then $KUBECTL -n "$NS" rollout restart -- "$kind/$job"; fi
}

run_cert_reissue() {
  local ns="$1" name="$2"
  # Só namespaces de workload: a root CA (simplimei-root-ca) mora em cert-manager.
  case "$ns" in
    simplimei|observability) ;;
    *) die "cert-reissue recusado: namespace fora da allowlist (simplimei|observability): $ns" ;;
  esac
  valid_k8s_name "$name" || die "cert-reissue recusado: nome de recurso inválido ($name)"
  case "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" in
    *root*|*-ca|*clusterissuer*|*cluster-issuer*)
      die "cert-reissue recusado: nunca delete certificado root/CA ($name)" ;;
  esac
  log "recuperação: delete do Certificate $ns/$name para forçar reemissão"
  printf '%s\n' "$KUBECTL -n $ns delete certificate -- $name"
  if $YES; then $KUBECTL -n "$ns" delete certificate -- "$name"; fi
}

ACTION="" ARG="" YES=false
while [ $# -gt 0 ]; do
  case "$1" in
    target-restart|cert-reissue)
      [ -z "$ACTION" ] || { usage; exit 2; }
      ACTION="$1" ;;
    --yes) YES=true ;;
    -h|--help) usage; exit 0 ;;
    -*) usage; exit 2 ;;
    *) [ -z "$ARG" ] || { usage; exit 2; }; ARG="$1" ;;
  esac
  shift
done
[ -n "$ACTION" ] && [ -n "$ARG" ] || { usage; exit 2; }

if [ "$ACTION" = "target-restart" ]; then
  run_target_restart "$ARG"
else
  case "$ARG" in */*) ;; *) die "cert-reissue: esperado <ns>/<name>" ;; esac
  NS_ARG="${ARG%%/*}" NAME="${ARG#*/}"
  [ "$NAME" = "${NAME%%/*}" ] || die "cert-reissue: esperado <ns>/<name> (sem / extra)"
  run_cert_reissue "$NS_ARG" "$NAME"
fi

if $YES; then log "ok: ação $ACTION executada"
else log "ok: plano exibido (dry-run; use --yes para executar)"; fi
