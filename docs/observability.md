# Observabilidade — decisão e operação

> Issue Projeto-ES-2026-2-G1/infra#1 (I3). Comandos operacionais: `docs/runbook.md` §Observabilidade.

## Decisão

Stack **Prometheus + Alertmanager + Grafana** (métricas/alertas) e **Fluent Bit + Loki** (logs), em manifests Kustomize puros (sem Helm/operators), no namespace `observability`:

| Componente | Versão pinada | Papel | Recursos (req → limit) |
|---|---|---|---|
| Prometheus | `v3.16.0` | coleta de métricas + regras de alerta | 100m/256Mi → 500m/1Gi |
| Alertmanager | `v0.35.0` | agrupamento/roteamento dos alertas (UI) | 10m/32Mi → 100m/128Mi |
| Grafana | `13.3.1` | dashboards (Prometheus + Loki) e acesso do time | 50m/128Mi → 500m/384Mi (teto folgado: boot CPU-bound) |
| node-exporter | `v1.12.1` | CPU/memória/disco/rede do nó (DaemonSet) | 10m/16Mi → 100m/64Mi |
| kube-state-metrics | `v2.20.0` | estado de Deployments/Pods/StatefulSets/PVCs | 20m/64Mi → 200m/256Mi |
| Loki | `3.7.10` | armazenamento de logs (single binary, filesystem) | 100m/256Mi → 500m/768Mi |
| Fluent Bit | `5.1.5` | coleta dos logs dos pods (DaemonSet) | 10m/32Mi → 100m/128Mi |

Retenção: métricas 15 dias (limite adicional de 4 GB) em PVC de 10 Gi; logs 7 dias em PVC de 5 Gi; Grafana 1 Gi; Alertmanager 1 Gi. Todos os PVCs usam a StorageClass default do cluster (`local-path` no K3s).

## Por que esta stack

- **Logstash + OpenSearch** (alternativa sugerida na issue) foi descartado: JVM com heap de 1–2 GB só para o OpenSearch, mais Logstash, em uma VM de 4 vCPU/12 GB que também roda backend, Postgres, Traefik e cert-manager. Loki compartilha o Grafana e usa ~1/4 dos recursos.
- **kube-prometheus-stack via Helm** traria Prometheus Operator, ServiceMonitors e ~10 CRDs para um cluster de 1 nó. Os manifests nativos deste diretório (7 componentes) cobrem o mesmo caso sem operador nem dependência de Helm no servidor.
- **Promtail** (par natural do Loki) foi descartado por estar em fim de vida; Fluent Bit é o coletor recomendado e já era sugerido na issue.

## Arquitetura

```
pods (todos os namespaces) ── Fluent Bit (DaemonSet) ──► Loki :3100 ◄── Grafana :3000 (Ingress grafana.simplimei.lan)
nó (hostNetwork) ──────────── node-exporter :9100 ─┐
objetos k8s ─────────────── kube-state-metrics :8080 ├─► Prometheus :9090 ──► Alertmanager :9093
cert-manager (HTTP) ─────── :9402 ─────────────────┘         (regras)
```

- Prometheus usa alvos estáticos (`node-exporter`, `kube-state-metrics` e `cert-manager`); métricas por pod (Actuator/Micrometer) ficam como follow-up quando o backend expuser `/metrics` — aí entram as annotations e o RBAC de service discovery.
- O certificado do próprio Grafana usa a CA interna (annotation `cert-manager.io/cluster-issuer: simplimei-ca`); se o cert-manager não estiver instalado o Ingress sobe sem TLS emitido (aviso no script).
- Alertmanager com entrega real (I4): receiver `webhook` genérico via `url_file` (Secret `alertmanager-webhook`, fora do Git), `send_resolved: true`, rota `severity=critical` com `repeat_interval: 1h` e `inhibit_rules`; sem isso os alertas só existiam na UI. Detalhes e matriz alerta→ação: `docs/auto-remediation.md`.

## Alertas

Regras em `k8s/observability/prometheus-config.yaml` (`rules.yml`):

| Alerta | Condição | Para |
|---|---|---|
| BackendUnavailable | Deployment `simplimei/backend` sem réplica disponível | 2m |
| PostgresUnavailable | StatefulSet `simplimei/postgres` sem réplica pronta | 2m |
| PodCrashLooping | > 3 restarts de container em 10m (`simplimei`/`observability`) | 5m |
| NodeMemoryHigh | memória do nó > 90% | 10m |
| NodeDiskFillingUp | projeção de disco cheio em 4h com < 20% livre (janela de 6h) | 30m |
| NodeDiskLow | disco raiz com < 10% livre | 5m |
| CertificateExpiringSoon | certificado expira em < 7 dias | 1h |
| CertificateNotReady | `Certificate` com condição Ready=False | 15m |
| TargetDown | node-exporter/kube-state-metrics/prometheus/alertmanager fora | 5m |
| CertManagerTargetDown | scrape do cert-manager falhou (warning; só com namespace `cert-manager` existente) | 5m |
| Watchdog | pipeline de monitoramento vivo (`vector(1)`, info) — silêncio = alarme | 0 |

## Limites conhecidos (aceitos nesta entrega)

- **Sem HA**: 1 réplica de cada componente e PVC `local-path` preso ao nó — perder a VM perde o histórico (métricas/logs não são fonte de verdade; o backup do Postgres e da CA continuam sendo os críticos).
- **Renovação/rotação de certificados não testadas** em ambiente real (mesma ressalva do TLS): o cert do Grafana é renovado pelo cert-manager (I11); a retenção configurada é aplicada pelo Prometheus (tempo/tamanho) e pelo compactor do Loki.
- **Logs de aplicação sem parsing estruturado**: com `Merge_Log On` + `Keep_Log Off`, o JSON do backend é mesclado no registro e re-serializado; não vira campo indexado (as labels do Loki são apenas namespace/pod/container).
- **Janela de perda de logs no restart**: a posição do tail fica em `emptyDir` (sobrevive a restart de container, não à recriação do pod); um rollout do Fluent Bit pode perder as linhas escritas durante a troca.
- **Porta 80/443 do Grafana** dependem do Traefik do K3s (web/websecure), como o ingress da aplicação.

## Aceite (evidências para a issue)

```bash
k3s kubectl -n observability get pods,pvc
k3s kubectl -n observability get certificate grafana-tls   # só existe depois do §TLS
# port-forward local (em outro terminal) e coleta:
k3s kubectl -n observability port-forward svc/prometheus 9090:9090
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job) \(.health)"'
curl -s localhost:3100/ready          # após port-forward svc/loki 3100:3100
curl -s localhost:3000/api/health     # após port-forward svc/grafana 3000:3000
```

Aceite: todos os pods `Running/Ready`; targets `node-exporter`, `kube-state-metrics`, `cert-manager` e `prometheus` em `up`; Loki `ready` e logs do namespace `simplimei` visíveis no Grafana; dashboards provisionados sem erro; tela de alertas do Alertmanager acessível. I4: `Watchdog` visível, `up{job="alertmanager"} == 1` e alerta sintético entregue/resolvido no destino (passo 7 do runbook).
