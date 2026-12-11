# infra

Infraestrutura do SimpliMEI (Projeto-ES-2026-2-G1): bootstrap, CI/registry, k8s, banco, TLS, backup e runbook.

## Regras

- Repositório **privado**; nenhum segredo versionado (ver `.gitignore`)
- Scripts **idempotentes**: reexecução segura em qualquer estado
- Runbook com **1 comando por passo**; cada passo verificado antes do próximo
- Commits, branches e PRs seguem o padrão da organização (Conventional Commits com nº da issue; PRs para `dev`)

## Mapa

| Caminho | Conteúdo |
|---|---|
| `provision/` | bootstrap do servidor de produção + cert-manager/CA interna (`cert-manager.sh`) + stack de observabilidade (`observability.sh`) + exemplo cron de backup (`cron.d/postgres-backup.example`, issue I12) |
| `.github/workflows/` | CI/registry da imagem do backend |
| `k8s/` | manifests k8s base/overlays (inclui `overlays/lab` descartável do smoke DPoP) + TLS (`k8s/tls`) + observabilidade (`k8s/observability`) |
| `scripts/` | operação: deploy, resposta a alertas (`remediate.sh`, issue I4), backup/restore do Postgres (`backup-postgres.sh`, `restore-postgres.sh`, issue I12) e smoke DPoP (`dpop-smoke.sh` + `dpop-proof-raw.mjs`, issue #73) |
| `docs/runbook.md` | manual operacional |
| `docs/auto-remediation.md` | decisão, matriz alerta→ação e limites da resposta a alertas (I4) |

## CI/registry

`.github/workflows/backend-ci.yml` testa o `backend` (checkout read-only via secret `BACKEND_DEPLOY_KEY` ou `BACKEND_READ_TOKEN`) e publica a imagem em `ghcr.io/projeto-es-2026-2-g1/backend`: tags `dev`/`dev-<sha>` em pushes para `dev`, `main`/`main-<sha>` em pushes para `main`. Sem a credencial, o job emite aviso e pula o build (gate). Rebuild manual: `gh workflow run backend-ci.yml` (disponível após o workflow estar na branch padrão).

## Bootstrap e deploy

- Cluster (VM Ubuntu, como root): `sudo provision/bootstrap.sh` — instala o K3s pinado (`v1.37.2+k3s1`) e aguarda o nó Ready; idempotente.
- Aplicação: `scripts/deploy.sh [local|lab|prod]` — valida o overlay (`k8s/overlays/<env>`), aplica com Kustomize e aguarda o rollout. Exige o namespace `simplimei` e o secret `simplimei-backend` (`--from-env-file`, fora do Git). `lab` é descartável (k3d) e serve ao smoke DPoP (#73).

Acompanhamento das tarefas de infra: Projeto-ES-2026-2-G1/.github#56

## Observabilidade

Stack de métricas, logs e dashboards (Prometheus, Alertmanager, Grafana, Loki, Fluent Bit) no namespace `observability`: `provision/observability.sh` aplica `k8s/observability` e imprime os acessos (o Secret `grafana-admin` é gerado uma única vez).
Uso e recuperação de senha: `docs/runbook.md` §Observabilidade; dashboards e datasources: `docs/observability.md`.
