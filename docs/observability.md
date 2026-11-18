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
- **kube-prometheus-stack via Helm** traria Prometheus Operator, ServiceMonitors e ~10 CRDs para um cluster de 1 nó. Os 8 manifests nativos deste diretório cobrem o mesmo caso sem operador nem dependência de Helm no servidor.
- **Promtail** (par natural do Loki) foi descartado por estar em fim de vida; Fluent Bit é o coletor recomendado e já era sugerido na issue.
- **Traefik self-signed / cert manual** não fornecem alertas nem dashboards; o stack é o entregável, não apenas "ter TLS na UI".

## Arquitetura

```
pods (todos os namespaces) ── Fluent Bit (DaemonSet) ──► Loki :3100 ◄── Grafana :3000 (Ingress grafana.simplimei.lan)
nó (hostNetwork) ──────────── node-exporter :9100 ─┐
objetos k8s ─────────────── kube-state-metrics :8080 ├─► Prometheus :9090 ──► Alertmanager :9093
cert-manager ────────────── :9402 ─────────────────┘         (regras)
```

- Prometheus descobre pods com as annotations `prometheus.io/scrape: "true"`, `prometheus.io/port` e `prometheus.io/path` (job `kubernetes-pods`) — caminho pronto para o backend expor Actuator/Micrometer; hoje o backend não expõe métricas de aplicação, então a saúde dele vem do kube-state-metrics (réplicas/restarts).
- O certificado do próprio Grafana usa a CA interna (annotation `cert-manager.io/cluster-issuer: simplimei-ca`); se o cert-manager não estiver instalado o Ingress sobe sem TLS emitido (aviso no script).
- Alertmanager sem integração externa nesta entrega (UI em port-forward); webhook/e-mail é o ponto de extensão da I4 (resposta automatizada).

## Alertas

Regras em `k8s/observability/prometheus-config.yaml` (`rules.yml`):

| Alerta | Condição | Para |
|---|---|---|
| BackendUnavailable | Deployment `simplimei/backend` sem réplica disponível | 2m |
| PostgresUnavailable | StatefulSet `simplimei/postgres` sem réplica pronta | 2m |
| PodCrashLooping | > 3 restarts de container em 10m no namespace `simplimei` | 5m |
| NodeMemoryHigh | memória do nó > 90% | 10m |
| NodeDiskFillingUp | projeção de disco cheio em 4h (janela de 6h) | 30m |
| CertificateExpiringSoon | certificado expira em < 7 dias | 1h |
| CertificateNotReady | `Certificate` com condição Ready=False | 15m |
| TargetDown | node-exporter/kube-state-metrics/cert-manager fora | 5m |

## Limites conhecidos (aceitos nesta entrega)

- **Sem HA**: 1 réplica de cada componente e PVC `local-path` preso ao nó — perder a VM perde o histórico (métricas/logs não são fonte de verdade; o backup do Postgres e da CA continuam sendo os críticos).
- **Renovação/rotação não testadas** em ambiente real (mesma ressalva do TLS): Prometheus não tem rotação própria; Loki aplica retenção pelo compactor.
- **Logs de aplicação sem parsing estruturado**: Fluent Bit envia a linha CRI com metadados de namespace/pod/container; JSON do backend é preservado na mensagem, mas não indexado campo a campo.
- **Porta 80/443 do Grafana** dependem do Traefik do K3s (web/websecure), como o ingress da aplicação.

## Aceite (evidências para a issue)

```bash
k3s kubectl -n observability get pods,pvc
k3s kubectl -n observability get certificate grafana-tls
# port-forward local e coleta:
k3s kubectl -n observability port-forward svc/prometheus 9090:9090
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job) \(.health)"'
curl -s localhost:3100/ready          # após port-forward svc/loki 3100:3100
curl -s localhost:3000/api/health     # após port-forward svc/grafana 3000:3000
```

Aceite: todos os pods `Running/Ready`; targets `node-exporter`, `kube-state-metrics` e `cert-manager` em `up`; Loki `ready` e logs do namespace `simplimei` visíveis no Grafana; dashboards provisionados sem erro; tela de alertas do Alertmanager acessível.
