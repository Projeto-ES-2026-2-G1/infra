# Runbook — SimpliMEI (infra)

> Manual operacional do ambiente em produção. Histórico do ambiente anterior: issue Projeto-ES-2026-2-G1/.github#52.

## Bootstrap

_(cluster K3s na VM)_

1. `sudo provision/bootstrap.sh` — instala o K3s pinado (`v1.37.2+k3s1`) e aguarda o nó ficar Ready; reexecutável (pula se a versão já estiver ativa).
2. Verificação: `k3s kubectl get nodes` (Ready) e `k3s kubectl get ingressclass` (traefik).

## Deploy

1. (uma vez) `k3s kubectl create namespace simplimei`
2. (uma vez; repetir na rotação) `k3s kubectl -n simplimei create secret generic simplimei-backend --from-env-file=<arquivo.env>` — arquivo fora do Git, com as chaves:

   ```env
   SPRING_DATASOURCE_URL=jdbc:postgresql://postgres:5432/projeto_es
   SPRING_DATASOURCE_USERNAME=<USUARIO>
   SPRING_DATASOURCE_PASSWORD=<SENHA_FORTE>
   POSTGRES_USER=<USUARIO>
   POSTGRES_PASSWORD=<SENHA_FORTE>
   ```

   `POSTGRES_USER` deve ser igual a `SPRING_DATASOURCE_USERNAME` (o Postgres cria o usuário no primeiro boot com essas credenciais).

3. `scripts/deploy.sh prod` — valida o overlay, aplica e aguarda o rollout do postgres e do backend.
4. Verificação: `k3s kubectl -n simplimei get pods,svc,ingress`.

## Banco de dados

Postgres in-cluster: StatefulSet `postgres:16` (1 réplica, PVC 5Gi, `PGDATA` em subpath) + Service headless `postgres:5432`, no namespace `simplimei`. Local usa `emptyDir` (dados efêmeros por design — perdem-se ao recriar o pod; dados persistentes só em `prod`).

### Verificar

```bash
k3s kubectl -n simplimei rollout status statefulset/postgres --timeout=180s
k3s kubectl -n simplimei exec statefulset/postgres -- pg_isready -d projeto_es
```

### Rotação de credenciais

1. Atualize a senha no Postgres primeiro: `k3s kubectl -n simplimei exec statefulset/postgres -- psql -U <USUARIO> -d projeto_es -c "ALTER USER <USUARIO> WITH PASSWORD '<NOVA_SENHA>';"`.
2. Aplique o Secret de forma idempotente (sem delete/recreate):

```bash
k3s kubectl -n simplimei create secret generic simplimei-backend \
  --from-env-file=<arquivo.env-atualizado> \
  --dry-run=client -o yaml | k3s kubectl apply -f -
```

3. Reinicie o backend para recarregar as variáveis: `k3s kubectl -n simplimei rollout restart deployment/backend` e aguarde `rollout status`.
4. Valide a conectividade nos logs: `k3s kubectl -n simplimei logs -l app=backend --tail=50`.

## TLS / HTTPS

_(a preencher)_

## Backup / Restore

_(a preencher — dump lógico com `pg_dump` a partir de um pod one-off no namespace `simplimei`, ou snapshot do PVC `data-postgres-0` do Postgres)_

## Operação (restart, logs, monitoramento, incidentes)

_(a preencher)_
