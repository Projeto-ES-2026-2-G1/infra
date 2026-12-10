# Resposta automatizada — decisão e operação

> Issue Projeto-ES-2026-2-G1/infra#2 (I4). Observabilidade: `docs/observability.md`. Comandos operacionais: `docs/runbook.md` §Observabilidade (passo 7).

## Decisão

Zero componente novo. A I4 fecha a cadeia **Prometheus → Alertmanager → destino humano** (webhook genérico via Secret), torna a própria cadeia observável (scrape do Alertmanager + `Watchdog`), fecha os gaps de restart nativo (liveness dos DaemonSets + liveness HTTP do backend) e documenta as ações manuais em `scripts/remediate.sh` (allowlist, dry-run por padrão). Nenhuma automação invoca o script e nenhum webhook muta o cluster nesta issue — mutação autônoma fica como issue própria (se um dia existir, pull-based com uma única ação permitida).

## Matriz alerta → ação

| Alerta | Automático (sem humano) | Humano (notificado) |
|---|---|---|
| BackendUnavailable | liveness `httpGet /api/health` recria pod travado (kubelet); ReplicaSet recria pod morto | notificar; restart manual (ver §Backend) |
| PostgresUnavailable | liveness `pg_isready` recria container travado | notificar; o script **recusa** qualquer ação (risco de dados) |
| PodCrashLooping | kubelet recria (backoff); causa é config/bug, não churn | notificar |
| NodeMemoryHigh | kubelet **evicta** pods sob pressão de memória | notificar; reduzir consumo/investigar vazamento |
| NodeDiskFillingUp / NodeDiskLow | kubelet faz image GC e rotação de logs; retenção Prom 4GB/15d e Loki 7d | notificar; journal/volumes manual |
| CertificateExpiringSoon | cert-manager renova a ~2/3 da vida | só informativo |
| CertificateNotReady | nada automático | notificar + `scripts/remediate.sh cert-reissue <ns>/<name>` (leaf only, nunca root) |
| TargetDown | restart nativo cobre pod travado, não scrape quebrado (config/serviço/rede) | notificar + `scripts/remediate.sh target-restart <job>` |
| CertManagerTargetDown | idem TargetDown (o script não cobre o job `cert-manager`) | notificar; investigar scrape do cert-manager |
| Watchdog | — | silêncio = alarme (pipeline de entrega morreu) |

## Backend (`BackendUnavailable`)

O backend é `replicas: 1` com `strategy: Recreate` (`k8s/base/deployment.yaml`): qualquer restart derruba a única réplica por alguns segundos. Escalar para 2 antes só evita downtime se o backend suportar múltiplas instâncias — com `Recreate`, o rollout ainda derruba todas as réplicas de uma vez; prefira janela de manutenção. Depois do rollout, valide `/api/health` e `/api/health/db`. **Antes de qualquer `rollout undo`/rollback de imagem, verifique o estado das migrações V9/V10/V11**: qualquer linha V9/V10/V11 em `flyway_schema_history` (sucesso **ou** falha) → `rollout undo`/rollback de imagem **PROIBIDO** (forward-only) e a recuperação é corrigir para frente com uma imagem corrigida; somente com count==0 (nenhuma linha V9/V10/V11) o teste sintético de undo é permitido — ver runbook §Rollout forward-only DPoP (V9/V10/V11) e §Política de falha (forward-only).

## Limites conhecidos (aceitos nesta entrega)

- **Responder mutante fora de escopo**: custo real 1–2 dias (imagem + CI + RBAC de escrita + dedupe/rate-limit), SPOF no mesmo nó single-node que deveria salvar, risco de loop. Declarado como não-entregável.
- **Single-node, HA e retenção**: ver `docs/observability.md` §Limites conhecidos; não há dead-man switch externo.
- **Circularidade**: se Prometheus/Alertmanager morrem, o `TargetDown` não é avaliado nem entregue; o sinal é o **silêncio** do `Watchdog` (que é `info` e cai no `repeat_interval: 4h` até existir rota dedicada — follow-up).
- **CronJobs de higiene fora**: kubelet + retenções já cobrem; o que sobra (journal/host) exige `hostPath`/privileged e pode apagar dado do Postgres/CA.
- **SMTP fora**: exige relay/credencial externa; webhook genérico (`url_file`) envia o JSON nativo do Alertmanager — serve qualquer endpoint HTTP que aceite esse payload (verificado em teste: endpoint incompatível responde 400 e o Alertmanager não retenta). Discord/Slack/Telegram exigem relay/adaptador ou os receivers nativos (`discord_configs`/`slack_configs`/`telegram_configs`), não o `webhook_configs` puro.
- **Backend**: `/api/health` é 200 estático (liveness-safe); só `/api/health/db` consulta o banco. Sem Actuator no backend (sem `spring-boot-starter-actuator`), então sem métricas por pod — follow-up quando o backend expuser `/metrics`.

## Aceite (VM, evidência na issue)

- `sudo ALERT_WEBHOOK_URL=... provision/observability.sh` verde e Secret montado.
- Alerta sintético: firing entregue em ~30s e resolved em até ~6 min (`group_interval: 5m`; evidência com timestamps das duas mensagens).
- `BackendUnavailable` real entregue e resolvido: antes de qualquer `rollout undo`, verifique o estado das migrações: primeiro defina `PGUSER="$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)"` (mesma atribuição do runbook gate (j)) e então conte com `k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -tAc "SELECT count(*) FROM flyway_schema_history WHERE version IN ('9','10','11');"`. Qualquer linha V9/V10/V11 (sucesso ou falha) → `rollout undo`/rollback de imagem é **PROIBIDO** (forward-only; a imagem antiga falha no `validate-on-migrate` e a V10 NOT NULL quebra o login): corrija para frente com uma imagem corrigida, conforme runbook §Rollout forward-only DPoP (V9/V10/V11) e §Política de falha (forward-only). Somente com count==0 (nenhuma linha V9/V10/V11) o teste sintético de undo é permitido e pode usar `rollout undo`: `k3s kubectl -n simplimei set image deploy/backend backend=invalid:invalid` (derruba a única réplica porque o backend usa `strategy: Recreate`), aguardar o firing (~3 min), `k3s kubectl -n simplimei rollout undo deploy/backend` + `rollout status`, resolved em até ~6 min. Não usar `scale --replicas=0`: com spec=0 a regra (`available < spec`) não dispara — verificado com o KSM v2.20.0 real.
- Recuperação nativa: pod de `kube-state-metrics` recriado sem intervenção.
- `Watchdog` visível e `up{job="alertmanager"} == 1`.
