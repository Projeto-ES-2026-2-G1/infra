#!/usr/bin/env bash
# Stack de observabilidade (Prometheus, Alertmanager, Grafana, Loki, node-exporter,
# kube-state-metrics, Fluent Bit) — issue infra#1. Idempotente.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NS="observability"

log() { printf '[observability] %s\n' "$*"; }
die() { printf '[observability] erro: %s\n' "$*" >&2; exit 1; }

# Sob sudo/root, kubectl procuraria /root/.kube/config; o kubeconfig do K3s cobre o caso.
if [ -z "${KUBECONFIG:-}" ] && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

# Mesmo padrão de scripts/deploy.sh: KUBECTL env > kubectl > k3s kubectl.
if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null 2>&1; then
    KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then
    KUBECTL="k3s kubectl"
  else
    die "kubectl não encontrado (instale kubectl ou rode na VM com K3s)"
  fi
fi

RECOVER_CMD="$KUBECTL -n $NS get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d"

log "aplicando namespace $NS"
$KUBECTL apply -f "$ROOT/k8s/observability/namespace.yaml"

# Senha do admin do Grafana: gerada uma única vez e nunca versionada. Se o Secret
# já existe, preservamos a senha atual (reexecutar não troca o login).
if $KUBECTL -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
  log "secret grafana-admin já existe — mantendo a senha atual"
  log "para recuperar a senha: $RECOVER_CMD"
else
  GRAFANA_PASSWORD="$(openssl rand -base64 24 | tr -d '\n/+=')"
  log "gerando secret grafana-admin (senha aleatória, fora do Git)"
  $KUBECTL -n "$NS" create secret generic grafana-admin \
    --from-literal=admin-password="$GRAFANA_PASSWORD" \
    --dry-run=client -o yaml | $KUBECTL apply -f -
  log "senha do admin do Grafana: $GRAFANA_PASSWORD"
  log "guarde a senha agora — ela não é exibida novamente"
  log "para recuperar depois: $RECOVER_CMD"
fi

# URL do webhook do Alertmanager: fora do Git, esperada via ALERT_WEBHOOK_URL.
# RESTART_AM=1 quando a URL do Secret é trocada (o Deployment lê no boot).
RESTART_AM=0
if $KUBECTL -n "$NS" get secret alertmanager-webhook >/dev/null 2>&1; then
  if [ -n "${ALERT_WEBHOOK_URL:-}" ]; then
    CUR_URL="$($KUBECTL -n "$NS" get secret alertmanager-webhook -o jsonpath='{.data.url}' | base64 -d)"
    if [ "$CUR_URL" != "$ALERT_WEBHOOK_URL" ]; then
      log "atualizando secret alertmanager-webhook (nova URL)"
      $KUBECTL -n "$NS" create secret generic alertmanager-webhook \
        --from-literal=url="$ALERT_WEBHOOK_URL" \
        --dry-run=client -o yaml | $KUBECTL apply -f -
      RESTART_AM=1
    else
      log "secret alertmanager-webhook já existe com a mesma URL — mantendo"
    fi
  else
    log "secret alertmanager-webhook já existe — mantendo a URL atual (defina ALERT_WEBHOOK_URL para trocar)"
  fi
else
  if [ -z "${ALERT_WEBHOOK_URL:-}" ]; then
    log "crie o Secret com: sudo ALERT_WEBHOOK_URL=<sua-url-real> $0"
    log "ou diretamente (nunca cole URL de exemplo — ela vira a URL de produção): $KUBECTL -n $NS create secret generic alertmanager-webhook --from-literal=url=<sua-url-real>"
    die "secret alertmanager-webhook não existe e ALERT_WEBHOOK_URL não está definido"
  fi
  log "gerando secret alertmanager-webhook (URL fora do Git)"
  $KUBECTL -n "$NS" create secret generic alertmanager-webhook \
    --from-literal=url="$ALERT_WEBHOOK_URL" \
    --dry-run=client -o yaml | $KUBECTL apply -f -
  # Sem RESTART_AM=1 aqui: na criação inicial o Deployment aplicado logo abaixo
  # já nasce montando o Secret novo — restart seria supérfluo.
fi

log "validando o render do kustomize"
$KUBECTL kustomize "$ROOT/k8s/observability" >/dev/null

# Sem a CA interna o Ingress do Grafana sobe sem Certificate e o Traefik serve o
# cert default self-signed: avisamos, mas o resto do stack funciona (não é fatal).
if ! $KUBECTL get clusterissuer simplimei-ca >/dev/null 2>&1; then
  log "aviso: ClusterIssuer 'simplimei-ca' ausente — o Ingress do Grafana ficará sem TLS emitido (rode provision/cert-manager.sh)"
fi

log "aplicando k8s/observability (kustomize)"
APPLY_OUT="$($KUBECTL apply -k "$ROOT/k8s/observability" 2>&1)"
printf '%s\n' "$APPLY_OUT"

# Os ConfigMaps não têm hash no nome e os componentes leem a config só no boot:
# sem restart após um UPDATE, o rollout status reportaria sucesso com a config antiga.
# O restart é por config alterada ("configured" no output do apply): reexecutar sem
# mudança não derruba nada — importante para o Fluent Bit, cujo DB de posição do
# tail fica em emptyDir e se perde a cada recriação do pod.
if grep -q "configmap/prometheus-config configured" <<<"$APPLY_OUT"; then
  $KUBECTL -n "$NS" rollout restart deploy/prometheus
fi
# O Secret é fora do Git e nunca aparece no output do apply -k: o restart por
# troca de URL usa a flag do bloco do Secret. Condição única: config e Secret
# mudando no mesmo run geram um único rollout restart.
if grep -q "configmap/alertmanager-config configured" <<<"$APPLY_OUT" || [ "$RESTART_AM" = "1" ]; then
  $KUBECTL -n "$NS" rollout restart deploy/alertmanager
fi
if grep -q "configmap/loki-config configured" <<<"$APPLY_OUT"; then
  $KUBECTL -n "$NS" rollout restart deploy/loki
fi
if grep -q "configmap/fluent-bit-config configured" <<<"$APPLY_OUT"; then
  $KUBECTL -n "$NS" rollout restart ds/fluent-bit
fi
if grep -Eq "configmap/grafana-(datasources|dashboards-config) configured" <<<"$APPLY_OUT"; then
  $KUBECTL -n "$NS" rollout restart deploy/grafana
fi

log "aguardando rollout (timeout 300s; 600s no Grafana)"
for target in deploy/prometheus deploy/alertmanager deploy/loki \
  deploy/kube-state-metrics ds/node-exporter ds/fluent-bit; do
  $KUBECTL -n "$NS" rollout status "$target" --timeout=300s
done
# Grafana: imagem de ~500 MB + boot lento (migrações + plugins); margem maior na primeira instalação.
$KUBECTL -n "$NS" rollout status deploy/grafana --timeout=600s

log "ok: stack de observabilidade pronta no namespace $NS"
cat <<EOF

Grafana (LAN): https://grafana.simplimei.lan
  adicione "grafana.simplimei.lan" ao /etc/hosts (ou use o port-forward abaixo)

Port-forwards (rode cada um em um terminal):
  $KUBECTL -n $NS port-forward svc/grafana 3000:3000        # http://localhost:3000
  $KUBECTL -n $NS port-forward svc/prometheus 9090:9090     # http://localhost:9090
  $KUBECTL -n $NS port-forward svc/alertmanager 9093:9093   # http://localhost:9093
EOF
