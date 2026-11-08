# Runbook — SimpliMEI (infra)

> Manual operacional do ambiente em produção. Histórico do ambiente anterior: issue Projeto-ES-2026-2-G1/.github#52.

## Bootstrap

_(cluster K3s na VM)_

1. `sudo provision/bootstrap.sh` — instala o K3s pinado (`v1.37.2+k3s1`) e aguarda o nó ficar Ready; reexecutável (pula se a versão já estiver ativa).
2. Verificação: `k3s kubectl get nodes` (Ready) e `k3s kubectl get ingressclass` (traefik).

## Deploy

1. (uma vez) `k3s kubectl create namespace simplimei`
2. (uma vez; repetir na rotação) `k3s kubectl -n simplimei create secret generic simplimei-backend --from-env-file=<arquivo.env>` — arquivo fora do Git.
3. `scripts/deploy.sh prod` — valida o overlay, aplica e aguarda o rollout.
4. Verificação: `k3s kubectl -n simplimei get pods,svc,ingress`.

## Banco de dados

_(a preencher)_

## TLS / HTTPS

_(a preencher)_

## Backup / Restore

_(a preencher)_

## Operação (restart, logs, monitoramento, incidentes)

_(a preencher)_
