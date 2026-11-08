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
| `provision/` | bootstrap do servidor de produção |
| `.github/workflows/` | CI/registry da imagem do backend |
| `k8s/` | manifests k8s base/overlays |
| `scripts/` | operação: deploy, backup/restore |
| `docs/runbook.md` | manual operacional |

Acompanhamento das tarefas de infra: Projeto-ES-2026-2-G1/.github#56
