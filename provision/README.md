# Provisionamento

Bootstrap idempotente do servidor de produção (issue Projeto-ES-2026-2-G1/.github#55).

Entregue: `provision/bootstrap.sh` (dependências + cluster por script oficial pinado) e `provision/cert-manager.sh` (cert-manager + CA interna para TLS — issue I11); verificações em `scripts/`. Critérios do servidor (RAM, disco dedicado, sem cap de processos/threads por uid, Docker, SSH): ver corpo da issue.
