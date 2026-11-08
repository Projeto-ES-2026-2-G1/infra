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

## CI/registry

`.github/workflows/backend-ci.yml` testa o `backend` (checkout read-only via secret `BACKEND_DEPLOY_KEY` ou `BACKEND_READ_TOKEN`) e publica a imagem em `ghcr.io/projeto-es-2026-2-g1/backend`: tags `dev`/`dev-<sha>` em pushes para `dev`, `main`/`main-<sha>` em pushes para `main`. Sem a credencial, o job emite aviso e pula o build (gate). Rebuild manual: `gh workflow run backend-ci.yml` (disponível após o workflow estar na branch padrão).

Acompanhamento das tarefas de infra: Projeto-ES-2026-2-G1/.github#56
