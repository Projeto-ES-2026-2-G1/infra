# Resposta automatizada — decisão e operação

> Issue Projeto-ES-2026-2-G1/infra#2 (I4). Observabilidade: `docs/observability.md`. Comandos operacionais: `docs/runbook.md` §Observabilidade (passo 7).

## Decisão

Zero componente novo. A I4 fecha a cadeia **Prometheus → Alertmanager → destino humano** (webhook genérico via Secret), torna a própria cadeia observável (scrape do Alertmanager + `Watchdog`), fecha os gaps de restart nativo (liveness dos DaemonSets + liveness HTTP do backend) e entrega as ações manuais como script allowlistado (`scripts/remediate.sh`). Nenhum webhook muta o cluster nesta issue — mutação autônoma fica como issue própria (se um dia existir, pull-based com uma única ação permitida).

## Matriz alerta → ação

| Alerta | Automático (sem humano) | Humano (notificado) |
|---|---|---|
| BackendUnavailable | liveness `httpGet /api/health` recria pod travado (kubelet); ReplicaSet recria pod morto | `scripts/remediate.sh --plan BackendUnavailable` orienta; restart só manual |
| PostgresUnavailable | liveness `pg_isready` recria container travado | notificar; o script **recusa** qualquer ação (risco de dados) |
| PodCrashLooping | kubelet recria (backoff); causa é config/bug, não churn | notificar |
| NodeMemoryHigh / NodeDiskFillingUp / NodeDiskLow | kubelet faz image GC e rotação de logs; retenção Prom 4GB/15d e Loki 7d | notificar; journal/volumes manual (`remediate.sh --plan NodeDiskLow` é só leitura) |
| CertificateExpiringSoon | cert-manager renova a ~2/3 da vida | só informativo |
| CertificateNotReady | nada automático | notificar + `remediate.sh --plan CertificateNotReady/<ns>/<name>` (leaf only, nunca root) |
| TargetDown / CertManagerTargetDown | probes nativas (liveness) + `remediate.sh --plan TargetDown/<deploy\|ds>/<name>` | notificar |
| Watchdog | — | silêncio = alarme (pipeline de entrega morreu) |

## Limites conhecidos (aceitos nesta entrega)

- **Responder mutante fora de escopo**: custo real 1–2 dias (imagem + CI + RBAC de escrita + dedupe/rate-limit), SPOF no mesmo nó single-node que deveria salvar, risco de loop. Declarado como não-entregável.
- **Circularidade**: se Prometheus/Alertmanager morrem, o `TargetDown` não é avaliado nem entregue; o sinal é o **silêncio** do `Watchdog`, não um alerta.
- **Single-node**: `NodeMemoryHigh`/disco cheio podem matar o próprio pipeline antes de qualquer ação; sem HA (PVC RWO), sem auto-scaling, sem dead-man switch externo (futuro).
- **CronJobs de higiene fora**: kubelet + retenções já cobrem; o que sobra (journal/host) exige `hostPath`/privileged e pode apagar dado do Postgres/CA.
- **SMTP fora**: exige relay/credencial externa; webhook genérico (`url_file`) atende Discord/Slack/Telegram sem amarrar fornecedor.
- **Backend**: `/api/health` é 200 estático (liveness-safe); só `/api/health/db` consulta o banco. Sem Actuator no backend (sem `spring-boot-starter-actuator`), então sem métricas por pod — follow-up quando o backend expuser `/metrics`.
