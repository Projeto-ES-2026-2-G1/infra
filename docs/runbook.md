# Runbook — SimpliMEI (infra)

> Manual operacional do ambiente em produção. Histórico do ambiente anterior: issue Projeto-ES-2026-2-G1/.github#52.

## Bootstrap

_(cluster K3s na VM)_

1. `sudo provision/bootstrap.sh` — instala o K3s pinado (`v1.37.2+k3s1`) e aguarda o nó ficar Ready; reexecutável (pula se a versão já estiver ativa).
2. Verificação: `k3s kubectl get nodes` (Ready) e `k3s kubectl get ingressclass` (traefik).

## Deploy

1. (uma vez) `k3s kubectl create namespace simplimei`
2. (uma vez; reexecutável — forma idempotente) `k3s kubectl -n simplimei create secret generic simplimei-backend --from-env-file=<arquivo.env> --dry-run=client -o yaml | k3s kubectl apply -f -` — arquivo fora do Git, com as chaves:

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

> `local` e `prod` são ambientes distintos (máquina local vs VM de produção), não
> alternáveis no mesmo cluster: `spec.volumeClaimTemplates` é imutável, então
> aplicar os dois overlays sobre o mesmo StatefulSet é rejeitado em qualquer
> direção. Para migrar de um para o outro, faça dump/restore dos dados e
> recrie o StatefulSet.

### Verificar

```bash
k3s kubectl -n simplimei rollout status statefulset/postgres --timeout=180s
k3s kubectl -n simplimei exec statefulset/postgres -- pg_isready -d projeto_es
```

### Rotação de credenciais

1. Atualize a senha no Postgres primeiro — via `\password` (interativo, a senha não passa pela linha de comando):

```bash
k3s kubectl -n simplimei exec -it statefulset/postgres -- \
  psql -U <USUARIO> -d projeto_es -c '\password <USUARIO>'
```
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

Dump lógico para o host (arquivo fora do Git):

```bash
k3s kubectl -n simplimei exec statefulset/postgres -- \
  pg_dump -U <USUARIO> -d projeto_es --clean --if-exists \
  > backup-projeto_es-$(date +%F).sql
```

Retenção: manter os N dumps mais recentes (ex.: `ls -1t backup-projeto_es-*.sql | tail -n +8 | xargs rm -f`) e copiar para fora da VM (`scp`/`rsync`) — dump que só existe na mesma VM do banco não protege contra perda do disco.

Restore (recria objetos por causa de `--clean`):

```bash
cat backup-projeto_es-<DATA>.sql | \
  k3s kubectl -n simplimei exec -i statefulset/postgres -- \
  psql -U <USUARIO> -d projeto_es
```

Verificação pós-restore: `psql -c '\dt'` lista as tabelas e `/api/health/db` retorna 200. Alternativa em disaster recovery: snapshot do PVC `data-postgres-0` na StorageClass (quando suportado), sempre com o Postgres parado ou `pg_backup_start`/`pg_backup_stop`.

## Operação (restart, logs, monitoramento, incidentes)

_(a preencher)_
