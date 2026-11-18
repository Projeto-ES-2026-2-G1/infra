# Provisionamento

Bootstrap idempotente do servidor de produção (issue Projeto-ES-2026-2-G1/.github#55).

Entregue: `provision/bootstrap.sh` (dependências + cluster por script oficial pinado), `provision/cert-manager.sh` (cert-manager + CA interna para TLS — issue I11) e `provision/observability.sh` (stack de observabilidade — issue I3); verificações em `scripts/`. Critérios do servidor (RAM, disco dedicado, sem cap de processos/threads por uid, Docker, SSH): ver corpo da issue.
