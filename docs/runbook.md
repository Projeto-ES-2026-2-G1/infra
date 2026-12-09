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

3. (uma vez) `k3s kubectl -n simplimei create secret docker-registry ghcr-pull --docker-server=ghcr.io --docker-username=<SEU-USUARIO-GITHUB> --docker-password=<PAT-com-read:packages> --dry-run=client -o yaml | k3s kubectl apply -f -` — o PAT precisa do escopo `read:packages`.
4. `scripts/deploy.sh prod` — valida o overlay, aplica e aguarda o rollout do postgres e do backend.
5. Verificação: `k3s kubectl -n simplimei get pods,svc,ingress`.

> Perfil Spring: somente o overlay `prod` define `SPRING_PROFILES_ACTIVE=prod` no container `backend` (patch strategic-merge em `k8s/overlays/prod/kustomization.yaml`, não vem do Secret). Os overlays `local` e `lab` mantêm o default `dev`. Efeito: em prod o backend emite logs em JSON (perfil `prod` do logback). Conferir sem exibir outros valores: `k3s kubectl kustomize k8s/overlays/prod | grep -A1 'name: SPRING_PROFILES_ACTIVE'` deve mostrar `value: prod`.

## Rollout forward-only DPoP (V9/V10)

Promoção do backend com DPoP (issues #55 e #56; smoke de aceite #73) por **digest imutável**. As migrações `V9__create_devices_and_dpop_proof_jtis.sql` e `V10__bind_access_tokens_to_devices.sql` vêm do backend em `origin/dev`; a V10 apaga todos os tokens existentes (`DELETE FROM access_tokens`) — o logout global é esperado — e torna `access_tokens.device_id` obrigatório.

Este procedimento é **forward-only**: execute os gates na ordem e não pule nenhum. Procedimentos existentes são referenciados, não repetidos: TLS em §TLS / HTTPS, smoke DPoP em §DPoP (I21) (produção em §Produção (após #55/#56)) e backup/restore em §Backup / Restore. O aceite em VM depende de #55 (bootstrap) e é acompanhado em #56; o smoke que fecha #73 é o de §DPoP (I21) → §Produção (após #55/#56).

### Gates obrigatórios (em ordem)

- [ ] **(a) Registrar a identidade do artefato.** Registre na issue de acompanhamento (#56) o commit da infra, o commit-fonte do backend, o `EXPECTED_IMAGE` obtido **de forma independente** do overlay (registry/CI) e o último `LAST_KNOWN_GOOD`. O artefato é construído e publicado pelo CI do backend a partir de `BACKEND_COMMIT`; promova o digest publicado, nunca uma tag mutável.

  ```bash
  INFRA_COMMIT="$(git rev-parse HEAD)"                 # repo infra (não o worktree de docs)
  BACKEND_COMMIT="$(git -C <backend> rev-parse origin/dev)"
  LAST_KNOWN_GOOD="$(k3s kubectl -n simplimei get deploy backend \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="backend")].image}')"
  # Obtenha o digest revisado no registry/CI — não copie do kustomization.yaml:
  docker buildx imagetools inspect ghcr.io/projeto-es-2026-2-g1/backend:<TAG-REVISADA> \
    --format '{{json .Manifest.Digest}}'
  EXPECTED_IMAGE="ghcr.io/projeto-es-2026-2-g1/backend@sha256:<DIGEST-REVISADO>"
  ```

  Neste PR de docs o pin do overlay permanece o `LAST_KNOWN_GOOD` (ainda não há artefato DPoP revisado); a troca do pin para `EXPECTED_IMAGE` faz parte do commit de promoção revisado, não deste PR.

- [ ] **(b) Ensaiar em ambiente não produtivo com o mesmo digest.** Ensaio **obrigatório** com o artefato exato (`EXPECTED_IMAGE`) e tokens realistas (usuário dedicado, login DPoP de verdade — não simule nem contorne autenticação). Rode a matriz de §DPoP (I21) até `0 FAIL` e guarde a evidência sanitizada. Ensaio com rebuild local (digest diferente) não conta.

  ```bash
  docker pull ghcr.io/projeto-es-2026-2-g1/backend@sha256:<DIGEST-REVISADO>
  # importe/rode exatamente esse artefato no cluster descartável de §DPoP (I21)
  ```

- [ ] **(c) Compatibilidade de clientes e comunicação da janela de logout.** A V10 invalida **todos** os tokens (logout global). Avise a janela com antecedência e confirme que os clientes usam DPoP e voltam a autenticar após o deploy. Registre a comunicação em #56.

- [ ] **(d) Go/no-go de TLS, DPoP e relógio (NTP).** Aborte o rollout antes de (e) se qualquer um falhar.

  ```bash
  # TLS — mesmo critério de §TLS / HTTPS, passo 6:
  # Verify return code 0 (ok), tls_verify=0, -checkend 604800 == 0
  timedatectl show --property=NTPSynchronized --value     # yes
  timedatectl timesync-status --property=Offset --value   # |offset| pequeno; documente o valor
  k3s kubectl -n simplimei exec deploy/backend -- date -u # compare com `date -u` do host
  ```

  DPoP valida `iat`/`exp`: NTP não sincronizado ou relógio divergente quebra a prova. Confirme também que o ensaio DPoP de (b) passou.

- [ ] **(e) Escalar o backend para 0 e confirmar que não há writers.** Espere a terminação e zero sessões de aplicação antes do backup final.

  ```bash
  k3s kubectl -n simplimei scale deploy/backend --replicas=0
  k3s kubectl -n simplimei wait --for=delete pod -l app=backend --timeout=120s
  k3s kubectl -n simplimei get pods -l app=backend        # deve listar nenhum pod
  PGUSER="$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -tAc \
    "SELECT count(*) FROM pg_stat_activity WHERE datname='projeto_es' AND pid <> pg_backend_pid();"
  ```

- [ ] **(f) Backup final com prefixo preservado, sha256 off-host e restore isolado cronometrado.** Use um prefixo dedicado (não entra na rotação dos backups agendados `backup-projeto_es-*`) e confirme o mesmo sha256 no host e no destino off-host.

  ```bash
  sudo BACKUP_PREFIX=pre-dpop-v10 BACKUP_DIR=/var/backups/simplimei-postgres \
    BACKUP_REMOTE=<user@host:/caminho/backups> scripts/backup-postgres.sh
  DUMP="$(ls -1t /var/backups/simplimei-postgres/pre-dpop-v10-*.sql | head -n1)"
  sha256sum "$DUMP" | tee "$DUMP.sha256"
  ssh <off-host> sha256sum "<caminho-remoto>/$(basename "$DUMP")"   # mesmo sha256 do host
  ```

  Faça um **restore real cronometrado** do dump em um banco isolado (sem tráfego) e registre a duração (`time psql ...`). `pg_restore --list` não se aplica a um dump SQL puro; quando usado, é apenas suplementar — não substitui o restore isolado. Procedimento geral: §Backup / Restore.

- [ ] **(g) Gate de render antes de aplicar.** Confirme exatamente **1** ocorrência da imagem de backend no render e que ela é `EXPECTED_IMAGE`.

  ```bash
  RENDER="$(k3s kubectl kustomize k8s/overlays/prod)"
  BACKEND_IMAGE_LINES="$(printf '%s\n' "$RENDER" | grep -F 'ghcr.io/projeto-es-2026-2-g1/backend')"
  [ "$(printf '%s\n' "$BACKEND_IMAGE_LINES" | grep -c .)" -eq 1 ] || { echo 'imagem de backend ausente ou duplicada no render' >&2; exit 1; }
  printf '%s\n' "$BACKEND_IMAGE_LINES" | grep -qF "image: $EXPECTED_IMAGE" || { echo 'render não aponta para EXPECTED_IMAGE' >&2; exit 1; }
  ```

  Se `EXPECTED_IMAGE` divergir do pin, atualize o overlay no commit de promoção revisado e repita (a)-(g). Não aplique com o pin antigo.

- [ ] **(h) Aplicar uma única vez com `scripts/deploy.sh prod`.** Não reexecute e **não** rode `kubectl rollout undo` se der timeout/erro: a V10 pode já ter sido aplicada e o undo é inválido. Inspecione o Flyway em (j) e siga §Política de falha (forward-only).

  ```bash
  scripts/deploy.sh prod
  ```

- [ ] **(i) Verificar a imagem em execução após o rollout.** Deployment, pod pronto e status precisam bater com o esperado.

  ```bash
  DEPLOY_IMAGE="$(k3s kubectl -n simplimei get deploy backend -o jsonpath='{.spec.template.spec.containers[?(@.name=="backend")].image}')"
  [ "$DEPLOY_IMAGE" = "$EXPECTED_IMAGE" ] || { echo "Deployment image=$DEPLOY_IMAGE != $EXPECTED_IMAGE" >&2; exit 1; }
  POD_IMAGE_ID="$(k3s kubectl -n simplimei get pods -l app=backend --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{" "}{.status.containerStatuses[0].imageID}{"\n"}{end}' \
    | awk '$1=="true" {print $2; exit}')"
  case "$POD_IMAGE_ID" in
    *"${EXPECTED_IMAGE##*@}") ;;   # imageID do pod termina no digest esperado
    *) echo "imageID do pod não confere: $POD_IMAGE_ID" >&2; exit 1 ;;
  esac
  k3s kubectl -n simplimei get deploy backend \
    -o jsonpath='generation={.metadata.generation} observed={.status.observedGeneration} updated={.status.updatedReplicas} available={.status.availableReplicas} desired={.spec.replicas}{"\n"}'
  ```

  Exija `generation == observedGeneration`, `updatedReplicas == desired` e `availableReplicas == desired`. A identidade é o `imageID` do runtime CRI, não o digest do Docker config; para inspeção no nó, use o método de §DPoP (I21), passo 5.

- [ ] **(j) Verificar Flyway (V9+V10) e o schema.** Exija V9 e V10 com `success=true`, na ordem, com os mesmos checksums do ensaio (b) e **zero** falhas.

  ```bash
  PGUSER="$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT installed_rank, version, success, checksum FROM flyway_schema_history WHERE version IN ('9','10') ORDER BY installed_rank;"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -tAc \
    "SELECT count(*) FROM flyway_schema_history WHERE success = false;"
  ```

  Schema (nomes exatos das migrations V9/V10 do backend `origin/dev`):

  ```bash
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT column_name, is_nullable, data_type FROM information_schema.columns WHERE table_name='access_tokens' AND column_name='device_id';"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='access_tokens'::regclass AND contype='f';"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT conname FROM pg_constraint WHERE conrelid IN ('devices'::regclass,'dpop_proof_jtis'::regclass) ORDER BY conname;"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT indexname FROM pg_indexes WHERE tablename IN ('devices','dpop_proof_jtis','access_tokens') ORDER BY indexname;"
  ```

  Esperado: `access_tokens.device_id` com `is_nullable=NO`, `data_type=uuid` e FK `REFERENCES devices(id) ON DELETE CASCADE`; constraints `devices_pkey`, `devices_jkt_length`, `devices_user_jkt_unique`, `dpop_proof_jtis_pkey`; índices `devices_last_seen_at_idx`, `dpop_proof_jtis_expires_at_idx`, `idx_access_tokens_device_id`. Divergência de nome/constraint = schema fora do esperado: pare e siga §Política de falha (forward-only).

- [ ] **(k) Canário pré-V10 rejeitado + novo login DPoP funcionando.** Guarde um token emitido **antes** da V10 apenas em memória (nunca no Git/log) e confirme que ele é rejeitado depois do rollout.

  ```bash
  export PRE_V10_TOKEN='<token-em-memoria>'
  curl -sS -o /dev/null -w '%{http_code}\n' --cacert <root-ca> \
    -H "Authorization: Bearer $PRE_V10_TOKEN" https://simplimei.lan/api/<rota-protegida>   # 401
  ```

  Em seguida, rode §DPoP (I21) → §Produção (após #55/#56) com `SMOKE_ENV=prod` (login-only) e exija `ssl_verify_result=0` e login/rota protegida passando. **Não** valide `SELECT count(*) FROM access_tokens = 0`: o primeiro login novo já repovoa a tabela; a prova do logout global é o token pré-V10 rejeitado. Sem tokens, provas ou senhas na evidência.

- [ ] **(l) Aplicar a política de falha (forward-only).** Ver §Política de falha (forward-only).

### Política de falha (forward-only)

> **Somente para frente (forward-only).** Depois que a V10 é aplicada, esta release não tem rollback. Reverter apenas a imagem do backend — tag/digest anterior ou `kubectl rollout undo` — é proibido: o código anterior não consegue inserir `access_tokens.device_id` (NOT NULL) e o login quebra. A única recuperação suportada é corrigir para frente com um novo deploy. Restaurar o backup é **recuperação de desastre**, não rollback: descarta todos os dados posteriores ao backup e não desfaz a migração de forma suportada; use somente quando não houver correção para frente viável e com a perda de dados explicitamente aceita.

| Estado observado | Ação permitida |
|---|---|
| V10 ainda não aplicada (inclui V9 aplicada) | Pode voltar a `LAST_KNOWN_GOOD`; ver §Incidentes. |
| `deploy.sh prod` com timeout/erro, estado da V10 incerto | Não reexecutar, não `rollout undo`; inspecionar `flyway_schema_history` (gate j) e classificar nas linhas abaixo. |
| V9/V10 `success=true` (banco na V10) | Forward-only: novo deploy com correção (novo digest e/ou migração futura). |
| Migração falhou / estado inconsistente | Corrigir a causa e seguir para frente; não editar `flyway_schema_history` nem aplicar DDL manual sem revisão. |
| Sem correção para frente viável | Restore completo do dump `pre-dpop-v10-*` (§Backup / Restore), em janela de manutenção, aceitando a perda dos dados posteriores ao backup. |

Backup é recuperação de desastre, não rollback: o restore também reverte os dados, não só o schema. Registre todos os gates e evidências sanitizadas em #56; feche #73 somente após o smoke de produção.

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

HTTPS no ingress via cert-manager + CA interna: a root `simplimei-root-ca` vive no namespace `cert-manager` e o `ClusterIssuer` `simplimei-ca` emite o leaf para o host `simplimei.lan`, gravado no Secret `simplimei-tls` (namespace `simplimei`).

1. Ordem: primeiro `sudo provision/bootstrap.sh` (cluster), depois `sudo provision/cert-manager.sh` (CRDs + CA), por fim `scripts/deploy.sh prod` — os recursos TLS só existem depois dos CRDs. O `deploy.sh prod` falha rápido sem o ClusterIssuer `simplimei-ca`, portanto não há caminho de self-heal via deploy.sh (o self-heal do ingress-shim só se aplica a manifests aplicados manualmente).
2. Instalação (idempotente — pode reexecutar):

```bash
sudo provision/cert-manager.sh
```

3. Deploy — o ingress patchado com TLS (`simplimei.lan`, secret `simplimei-tls`, annotation `cert-manager.io/cluster-issuer: simplimei-ca`) faz o ingress-shim criar o `Certificate` e emitir o cert automaticamente:

```bash
scripts/deploy.sh prod
```

4. Verificar a emissão (o ingress-shim cria o `Certificate` com o mesmo nome do Secret TLS — `simplimei-tls` — por isso o recurso se chama assim e não `simplimei`):

```bash
k3s kubectl -n simplimei wait --for=condition=Ready certificate/simplimei-tls --timeout=120s
```

5. Distribuir a root ao time (extraída do Secret `simplimei-root-ca`) e instalar no cliente:

```bash
k3s kubectl -n cert-manager get secret simplimei-root-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > simplimei-root-ca.crt
```

Confiança no cliente — Linux (trust store) ou por chamada (`curl`/`openssl`):

```bash
sudo cp simplimei-root-ca.crt /usr/local/share/ca-certificates/simplimei-root-ca.crt && sudo update-ca-certificates
curl --cacert simplimei-root-ca.crt https://simplimei.lan/api/health
```

6. Smoke-test de **outra máquina da rede que não a VM do cluster** (outro segmento/notebook da LAN), com `H=simplimei.lan` e a root exportada no passo 5 — resolução, porta, cadeia e validade. Definição de "de fora da rede" neste ambiente: outra máquina do segmento que roteia até a VM (não a VM, não de dentro do cluster); hotspot/4G só se aplicarem quando houver exposição pública — hoje não há. `simplimei.lan` não é DNS público — aponte a entrada no cliente de teste (`/etc/hosts` com o IP da VM, ou o DNS interno da rede); sem isso o passo 1 falha e não é problema de TLS. Transporte da root da VM para o cliente: `scp <usuario>@<IP-VM>:~/simplimei-root-ca.crt .`

```bash
export H=simplimei.lan
getent hosts "$H"
nc -vz $H 443
openssl s_client -connect $H:443 -servername $H -CAfile simplimei-root-ca.crt </dev/null 2>&1 | grep 'Verify return code'
openssl s_client -connect $H:443 -servername $H </dev/null 2>/dev/null | openssl x509 -noout -issuer -dates -checkend 604800
curl -sS -o /dev/null -w '%{http_code} tls_verify=%{ssl_verify_result}\n' --cacert simplimei-root-ca.crt https://$H/api/health
```

`Verify return code` deve ser `0 (ok)`, `tls_verify=0` e `-checkend 604800` sai 0 (válido por mais de 7 dias). `getent hosts` honra o `/etc/hosts` (o `dig` não — só DNS). Nunca use `curl -k` como evidência — sem a root confiável, um MITM passaria no teste. Registrar na issue os outputs literais de issuer/notAfter/tls_verify.

Porta 80 continua atendendo em claro por default do Traefik (sem redirect HTTP→HTTPS) — acesse sempre por `https://`; redirect é escopo futuro (`docs/tls-research.md` §6). Não é defeito deste aceite.

Confirmações de renovação (colete junto com as evidências): `notAfter`/`renewalTime` do leaf e a checagem de que a política da root é honrada:

```bash
k3s kubectl -n simplimei get certificate simplimei-tls -o jsonpath='{.status.notAfter}{" renewalTime="}{.status.renewalTime}{"\n"}'
k3s kubectl explain certificate.spec.renewal
k3s kubectl -n cert-manager get certificate simplimei-root-ca -o jsonpath='{.spec.renewal.policy}{"\n"}'
```

7. Troubleshoot: emissão travada — ver o `Certificate` e o evento real do `describe` (o leaf padrão tem validade de 90d e o cert-manager renova a 2/3 da vida, ~60d, sem intervenção):

```bash
k3s kubectl get certificate -A
k3s kubectl -n simplimei describe certificate simplimei-tls
k3s kubectl logs -n cert-manager deploy/cert-manager
```

Se o cert não é emitido: confira a annotation `cert-manager.io/cluster-issuer` no ingress (`k3s kubectl -n simplimei get ingress -o yaml`) e se os CRDs existem (`k3s kubectl get clusterissuer`). Reemissão do leaf (o ingress-shim recria): `k3s kubectl -n simplimei delete certificate simplimei-tls`. A root não renova sozinha (`renewal.policy: Disabled` por decisão — renovar geraria nova chave sem reemitir os leafs): trocá-la exige reemitir a root, redistribuir o `.crt` e reemitir os leafs.

Arquitetura e alternativas: `docs/tls-research.md` (por que CA interna vs Traefik ACME/Let's Encrypt). Nota: o `spec.tls` do ingress seleciona o certificado por SNI; a habilitação de TLS em si vem do default do chart Traefik do K3s (`websecure` com TLS ativo).

## DPoP (I21)

Validação fim a fim da prova DPoP pelo Ingress Traefik (issue
Projeto-ES-2026-2-G1/.github#73). O objetivo é provar que o `htu` assinado pelo
cliente coincide com a URL pública reconstruída pelo backend atrás do Traefik,
sem `htu mismatch`, e que `X-Forwarded-*`/`Forwarded` enviados pelo cliente não
substituem os valores do proxy.

A evidência em cluster descartável (k3d) é **pré-produção**. A issue #73 só
fecha depois de executar o mesmo smoke no caminho de produção (#55/#56), com
`ssl_verify_result=0`. Não altere o Traefik sem uma divergência demonstrada
neste smoke.

### Pré-requisitos

- `curl`, `jq`, `node` >= 18, `openssl`, `timeout`, `k3d` v5.9.0, `kubectl` e Docker.
  Instalação do k3d em `~/.local/bin`:
  `curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | TAG=v5.9.0 K3D_INSTALL_DIR="$HOME/.local/bin" USE_SUDO=false bash`.
- Checkout limpo do backend em `origin/dev` (o checkout de trabalho pode estar
  em outra branch sem DPoP). Registre o SHA testado.
- CA do ambiente para `--cacert`. **Nunca** use `curl -k` como evidência.
- Acesso aos logs do backend para correlacionar o motivo de cada 401.

### Laboratório descartável (k3d)

Defina os caminhos absolutos dos checkouts e execute os blocos deste
laboratório no mesmo shell: eles reutilizam `BACKEND_REPO`, `INFRA_DIR`,
`TLS_DIR`, `TLS_HOST`, `NODE_IP` e `PF`. Ajuste os valores antes de começar:

```bash
BACKEND_REPO=/caminho/para/backend
INFRA_DIR=/caminho/para/infra
TLS_DIR=/tmp/opencode/lab-tls
TLS_HOST=simplimei.lan
TLS_PROBE_LOG=/tmp/opencode/lab-tls-probe.log
```

1. Construa a imagem a partir de `origin/dev` e confira o artefato:

```bash
git -C "$BACKEND_REPO" fetch origin dev
git -C "$BACKEND_REPO" worktree add /tmp/opencode/backend-73 origin/dev
cd /tmp/opencode/backend-73
git rev-parse HEAD
./gradlew bootJar -x test --no-daemon
JAR="$(ls build/libs/*.jar | grep -v -- '-plain' | head -n1)"
sha256sum "$JAR"
unzip -p "$JAR" BOOT-INF/classes/application.yml | grep -A1 forward-headers-strategy
unzip -l "$JAR" | grep -E 'DpopAuthenticationFilter|DpopProofVerifier'
mkdir -p /tmp/opencode/backend-image-73
cp "$JAR" /tmp/opencode/backend-image-73/app.jar
docker build -f "$INFRA_DIR/docker/Dockerfile" -t backend-ci-local:73 /tmp/opencode/backend-image-73
```

`forward-headers-strategy` deve ser `native` e as classes DPoP devem aparecer.
Registre o SHA do commit, o SHA256 do jar e os SHA256 de
`scripts/dpop-proof.mjs` e `scripts/dpop-proof-raw.mjs`.

2. Suba o cluster com o mesmo pin de K3s da produção (Traefik 3.7.15 embutido):

```bash
k3d cluster create dpop-lab --image rancher/k3s:v1.37.2-k3s1 --no-lb
export KUBECONFIG="$(k3d kubeconfig write dpop-lab)"
kubectl wait --for=condition=Ready node --all --timeout=180s
k3d image import backend-ci-local:73 -c dpop-lab
NODE_IP="$(docker inspect k3d-dpop-lab-server-0 --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')"
kubectl -n kube-system get svc traefik
```

Import the locally built image into the K3s containerd runtime before applying
the lab overlay: its `imagePullPolicy: Never` deliberately prevents registry
pulls. Repeat `k3d image import` after recreating the cluster.

O caminho é `node:443 -> svclb-traefik -> Traefik`, sem LB extra do k3d. Se
`NODE_IP:443` não responder no seu Docker, recrie com
`-p 443:443@loadbalancer -p 80:80@loadbalancer` e use
`RESOLVE=simplimei.lan:443:127.0.0.1`; registre o hop adicional na evidência
e importe novamente a imagem no cluster recriado.

3. Gere a CA/leaf de laboratório com SAN `simplimei.lan` e crie o Secret TLS
   (não use cert-manager no lab):

```bash
mkdir -p "$TLS_DIR"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "$TLS_DIR/lab-ca.key" -out "$TLS_DIR/lab-ca.crt" -subj '/CN=simplimei-lab-ca'
openssl req -newkey rsa:2048 -nodes -keyout "$TLS_DIR/lab-tls.key" -out "$TLS_DIR/lab-tls.csr" -subj "/CN=$TLS_HOST"
printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$TLS_HOST" > "$TLS_DIR/san.ext"
openssl x509 -req -in "$TLS_DIR/lab-tls.csr" -CA "$TLS_DIR/lab-ca.crt" -CAkey "$TLS_DIR/lab-ca.key" -CAserial "$TLS_DIR/lab-ca.srl" -CAcreateserial -days 2 -out "$TLS_DIR/lab-tls.crt" -extfile "$TLS_DIR/san.ext"
openssl x509 -in "$TLS_DIR/lab-tls.crt" -noout -ext subjectAltName
kubectl create namespace simplimei --dry-run=client -o yaml | kubectl apply -f -
kubectl -n simplimei create secret tls simplimei-tls --cert="$TLS_DIR/lab-tls.crt" --key="$TLS_DIR/lab-tls.key" --dry-run=client -o yaml | kubectl apply -f -
```

4. Crie o Secret do backend (dados efêmeros, somente lab), aplique o overlay
   `lab` (espelha host/TLS/path/classe do prod; imagem/pull policy/Postgres são
   deltas intencionais) e valide o TLS do Ingress depois do deploy:

```bash
cat > /tmp/opencode/lab-backend.env <<'EOF'
SPRING_DATASOURCE_URL=jdbc:postgresql://postgres:5432/projeto_es
SPRING_DATASOURCE_USERNAME=projeto_es
SPRING_DATASOURCE_PASSWORD=lab-only-password
POSTGRES_USER=projeto_es
POSTGRES_PASSWORD=lab-only-password
EOF
kubectl -n simplimei create secret generic simplimei-backend --from-env-file=/tmp/opencode/lab-backend.env --dry-run=client -o yaml | kubectl apply -f -
(
  cd "$INFRA_DIR" || exit 1
  ./scripts/deploy.sh lab
)
kubectl -n simplimei get svc backend -o jsonpath='{.spec.type}{"\n"}'   # ClusterIP

# O Ingress/TLS só é criado pelo deploy; aguarde o Traefik reconciliar.
tls_ok=0
for attempt in {1..15}; do
  if timeout 5 openssl s_client \
      -connect "$NODE_IP:443" \
      -servername "$TLS_HOST" \
      -CAfile "$TLS_DIR/lab-ca.crt" \
      -verify_hostname "$TLS_HOST" \
      -verify_return_error \
      </dev/null >"$TLS_PROBE_LOG" 2>&1; then
    tls_ok=1
    break
  fi
  sleep 2
done
if [ "$tls_ok" -ne 1 ]; then
  cat "$TLS_PROBE_LOG" >&2
  printf 'probe TLS falhou após 15 tentativas\n' >&2
  exit 1
fi
printf 'probe TLS: OK\n'
```

5. Confirme a identidade da imagem no **containerd**. O K3s 1.37 não traz
   `crictl` no PATH do nó; baixe o binário e copie para o nó descartável. A
   comparação é entre o ID do nó e o `imageID` do pod (mesmo runtime CRI); não
   compare com o config digest do Docker, que pode ser outro formato:

```bash
curl -fsSLo /tmp/crictl.tgz https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.37.0/crictl-v1.37.0-linux-amd64.tar.gz
tar -xzf /tmp/crictl.tgz -C /tmp crictl
docker cp /tmp/crictl k3d-dpop-lab-server-0:/tmp/crictl
NODE_IMAGE_ID="$(docker exec k3d-dpop-lab-server-0 /tmp/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock inspecti -o json backend-ci-local:73 | jq -r '.status.id')"
POD_IMAGE_ID="$(kubectl -n simplimei get pod -l app=backend -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' | sed 's/^.*@//')"
printf 'node=%s pod=%s\n' "$NODE_IMAGE_ID" "$POD_IMAGE_ID"
[ "$NODE_IMAGE_ID" = "$POD_IMAGE_ID" ]
```

Em produção (#55/#56), instale `crictl` no host/VM e use o mesmo endpoint
`unix:///run/k3s/containerd/containerd.sock` (com `sudo` se o socket exigir).

6. Exponha o backend só no loopback para os casos reversos e rode o smoke:

```bash
kubectl -n simplimei port-forward svc/backend 18080:8080 >/tmp/opencode/pf.log 2>&1 &
PF=$!; trap 'kill "$PF" 2>/dev/null || true' EXIT
smoke_status=0
(
  cd "$INFRA_DIR" || exit 1
  set -o pipefail
  SMOKE_ENV=lab BASE_URL="https://$TLS_HOST" \
  CA_CERT="$TLS_DIR/lab-ca.crt" RESOLVE="$TLS_HOST:443:$NODE_IP" \
  BACKEND_DIR=/tmp/opencode/backend-73 SMOKE_REGISTER=1 \
  SMOKE_DIRECT_URL=http://127.0.0.1:18080 \
  SMOKE_LOG_CMD='kubectl -n simplimei logs deploy/backend --since=1h' \
  ./scripts/dpop-smoke.sh 2>&1 | tee /tmp/opencode/dpop-lab-evidence.txt
) || smoke_status=$?
if [ "$smoke_status" -ne 0 ]; then
  printf 'smoke ou gravação da evidência falhou\n' >&2
  exit "$smoke_status"
fi
```

O script não imprime token, prova, senha ou chave. O bloco acima usa
`set -o pipefail` e `2>&1`: o pipeline retorna não-zero se o smoke ou a
gravação da evidência falhar, e o arquivo inclui as linhas `FAIL`. O script usa
um `jti` novo em cada caso; o replay aceita uma prova nova imediatamente antes
e a reutiliza em seguida (par adjacente, sem depender da prova do caso 3).

### Matriz de testes

Cada 401 precisa de `WWW-Authenticate: DPoP algs="ES256"` e do motivo no log
`Request rejected: DPoP proof <motivo>`. O caso 14 (404) não pode ter esse
header nem corpo `404 page not found` (Traefik). Casos 19/20 são diagnóstico
não-gate: Spring `native` confia em peers privados (`127/8`, `10/8`,
`172.16/12`, `192.168/16`, `169.254/16`), então um spoof direto confiável pode
retornar 200 por design; o gate real é o caminho Traefik + Service ClusterIP.

| # | Caso | Esperado |
|---|---|---|
| 0 | health pelo Ingress (TLS) | 200 |
| 1 | registro (somente lab) | 201 |
| 2 | login | 200 |
| 3 | rota protegida | 200 |
| 4 | prova de URL interna | 401 `htu mismatch` |
| 5 | `X-Forwarded-*` forjados + prova forjada | 401 `htu mismatch` |
| 5b | `Forwarded` RFC 7239 + prova forjada | 401 `htu mismatch` |
| 6 | `X-Forwarded-*` forjados + prova pública | 200 |
| 6b | `Forwarded` + prova pública | 200 |
| 7 | `htu` com `:443`, request implícito | 200 |
| 8 | `htu` implícito, request `Host: host:443` | 200 |
| 9 | `htu` e `Host` com `:443` | 200 |
| 10 | `htu` com `:8443` | 401 `htu mismatch` |
| 11 | `htu` com `http://` sobre HTTPS | 401 `htu mismatch` |
| 12 | query string chega à app | 200 |
| 13 | trailing slash divergente | 401 `htu mismatch` |
| 14 | trailing slash coincidente | 404 da app, sem challenge |
| 15 | replay da mesma prova | 401 `replayed jti` |
| 16 | prova sem `ath` | 401 `ath mismatch` |
| 16b | `ath` de outro token | 401 `ath mismatch` |
| 17 | prova pública enviada direto ao backend | 401 `htu mismatch` |
| 18 | prova da URL direta enviada direto | 200 |
| 19 | diagnóstico: spoof direto confiável | registrar observado |
| 20 | diagnóstico: prova forjada direto | registrar observado |

### Evidência lab (pré-produção)

Execução de 2026-12-03 no cluster descartável `dpop-lab`, com a imagem construída
do backend `origin/dev`:

- Backend: `a99be0c2f3353a8070471210c3913aadf7e0bf26`; jar
  `sha256:69c31d39d4b7a915ac7786b8ba43a23f260ffa01dc099efd941e64ef9542c5a9`.
- Prova: `scripts/dpop-proof.mjs` `sha256:b00e3ed8b0555e7be60936dce051c05816123de5061833a5544bacbc5aef6a57`;
  helper literal `sha256:7ad637c6cc5547b72582964b0ecf4637d18d735594aad78ac73e540017f6f9d7`.
- K3s `v1.37.2+k3s1`; Traefik `rancher/mirrored-library-traefik:3.7.15`,
  chart `41.6.101+up41.6.1`; Ingress host `simplimei.lan`, classe `traefik`,
  path `/` Prefix, `tls.secretName simplimei-tls`; Service `backend` ClusterIP.
- Identidade: nó e pod ambos `sha256:72648d1c6efa6b036ae0a6f97e390a835c38be12eaf12e7db4c5f05829169cf7`.
- Smoke (inclui a revisão para manter segredos fora de argv): **23 gates PASS,
  0 FAIL**. Motivos nos logs: `8 htu mismatch`,
  `2 ath mismatch`, `1 replayed jti` (o oitavo `htu mismatch` é o diagnóstico 20).
  Caso 14 respondeu 404 da aplicação, sem `WWW-Authenticate` e sem
  `404 page not found` do Traefik. Diagnóstico 19 retornou 200 (peer
  `127.0.0.1` confiável, por design) e 20 retornou 401; ambos não-gate.
- Segunda execução em modo **login-only** (`SMOKE_REGISTER=0`, mesmo usuário
  dedicado): 22 gates PASS, 0 FAIL (registro pulado), mesmo resultado.
- Nenhuma alteração no Traefik foi necessária. #73 segue aberta até a repetição
  em produção (#55/#56) com `ssl_verify_result=0`.

### Evidências e versões

- Anexe a saída sanitizada do smoke (`PASS/FAIL/INFO` e totais), sem tokens,
  provas, senhas, chaves ou query com dados de usuário.
- Colete os motivos observados no log (só a linha sanitizada):

```bash
kubectl -n simplimei logs deploy/backend --since=15m \
  | grep 'Request rejected: DPoP proof' \
  | sed -E 's/.*(htu mismatch|replayed jti|ath mismatch).*/\1/' | sort | uniq -c
```

- Registre `k3s --version`, a imagem/chart do Traefik, o SHA do backend, o
  SHA256 do jar e os IDs de imagem do nó/pod:
  `kubectl -n kube-system get deploy traefik -o jsonpath='{..image}'` e
  `kubectl -n kube-system get helmchart traefik -o jsonpath='{.spec.chart}'`.
- Confira o Ingress efetivo: host `simplimei.lan`, classe `traefik`, path `/`
  sem rewrite e `tls.secretName: simplimei-tls`.
- `curl -sS -o /dev/null -w '%{http_code} ssl_verify_result=%{ssl_verify_result}\n' --cacert /caminho/para/ca.crt https://simplimei.lan/api/health`
  deve retornar `200 ssl_verify_result=0`.

### Produção (após #55/#56)

Repita o mesmo script com `SMOKE_ENV=prod`, sem registro, usando um usuário
dedicado (login-only), a root interna e o port-forward `svc/backend` para os
casos 17-20. Exemplo sanitizado (não versione as credenciais):

```bash
INFRA_DIR=/caminho/para/infra
k3s kubectl -n simplimei port-forward svc/backend 18080:8080 >/tmp/pf.log 2>&1 &
export SMOKE_USER='<usuario-smoke>'   # leia do cofre/secret; não versione
export SMOKE_PASS='<senha-do-usuario-smoke>'
smoke_status=0
(
  cd "$INFRA_DIR" || exit 1
  set -o pipefail
  SMOKE_ENV=prod BASE_URL=https://simplimei.lan \
  CA_CERT=/caminho/para/simplimei-root-ca.crt \
  BACKEND_DIR=/tmp/opencode/backend-73 SMOKE_IDENTIFIER="$SMOKE_USER" \
  SMOKE_PASSWORD="$SMOKE_PASS" SMOKE_DIRECT_URL=http://127.0.0.1:18080 \
  SMOKE_LOG_CMD='k3s kubectl -n simplimei logs deploy/backend --since=1h' \
  ./scripts/dpop-smoke.sh 2>&1 | tee /tmp/opencode/dpop-prod-evidence.txt
) || smoke_status=$?
if [ "$smoke_status" -ne 0 ]; then
  printf 'smoke ou gravação da evidência falhou\n' >&2
  exit "$smoke_status"
fi
```

`SMOKE_REGISTER` não é usado em produção. #73 permanece aberta até esta
execução passar com `ssl_verify_result=0` e os casos 17/18 também passarem.

### Alteração condicional do Traefik

Não altere o Traefik de forma especulativa. Só abra o commit de correção se um
caso do caminho Traefik divergir; antes, confirme a configuração efetiva:

```bash
k3s kubectl -n kube-system get helmchart traefik -o yaml
k3s kubectl -n kube-system get deploy traefik -o jsonpath='{..args}'
```

A correção mínima, se necessária, é um `HelmChartConfig` do chart embutido com
`ports.web.forwardedHeaders` e `ports.websecure.forwardedHeaders` contendo
`insecure: false` e `trustedIPs: []` (ou apenas o proxy L7 real). Nunca use
`insecure: true`, CIDRs de pods/clientes ou `serversTransport.insecureSkipVerify`.
Se a causa raiz for o backend confiar em `Host`/`Forwarded`/`X-Forwarded-*`
fora do Traefik, abra issue no backend e não altere o Traefik.

## Backup / Restore

Backup automático do banco (issue #27): `scripts/backup-postgres.sh` faz dump lógico via `exec` no StatefulSet (usuário lido do Secret `simplimei-backend`), retém os N mais recentes e opcionalmente copia para fora da VM. Sem `--yes`/confirmação porque backup não é destrutivo; restore exige `--yes`.

> Nota (verificação do backend): a checagem é **fail-closed** — erro de consulta (API/RBAC/rede/timeout) aborta o `--yes` sem retry; o dry-run apenas avisa e sai 0. Deploy/backend ausente conta como 0. O seletor de pods é lido de `.spec.selector.matchLabels`; pods `Terminating`/pendentes contam como vivos, por isso o passo 6 (aguardar sumirem) é obrigatório. `--allow-live-backend` só libera backend *vivo* e nunca mascara erro de verificação. RBAC necessário: `get deployments`, `list pods`, `get secrets`, `get statefulsets`, `create pods/exec` (namespace `simplimei`).

1. Backup manual imediato:

```bash
sudo BACKUP_DIR=/var/backups/simplimei-postgres RETENTION=7 scripts/backup-postgres.sh
```

2. Agendamento diário (cron no host, 03h) — ajuste o caminho absoluto do script para onde o repo está clonado na VM e o `BACKUP_REMOTE`:

```bash
sudo cp provision/cron.d/postgres-backup.example /etc/cron.d/postgres-backup
sudo chmod 644 /etc/cron.d/postgres-backup
```

3. Verificação do agendamento (dumps + log):

```bash
ls -l /var/backups/simplimei-postgres
tail -n 20 /var/log/postgres-backup.log
```

4. Cópia para fora da VM (quando `BACKUP_REMOTE` vazio, só existe cópia local — não protege contra perda do disco):

```bash
sudo BACKUP_REMOTE=user@host:/path/backups scripts/backup-postgres.sh
```

5. Escalar backend para 0 (janela de manutenção):

```bash
k3s kubectl -n simplimei scale deploy/backend --replicas=0
```

6. Aguardar terminação:

```bash
k3s kubectl -n simplimei wait --for=delete pod -l app=backend --timeout=120s
```

7. Dry-run do plano:

```bash
sudo scripts/restore-postgres.sh /var/backups/simplimei-postgres/backup-projeto_es-<DATA>.sql
```

8. Restore (`--yes` executa; faz pre-backup salvo `--no-pre-backup`; recusa com backend vivo salvo `--allow-live-backend`):

```bash
sudo scripts/restore-postgres.sh /var/backups/simplimei-postgres/backup-projeto_es-<DATA>.sql --yes
```

9. Verificação pós-restore:

```bash
k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)" -d projeto_es -c '\dt'
```

10. Voltar backend:

```bash
k3s kubectl -n simplimei scale deploy/backend --replicas=1
```

11. Aguardar rollout:

```bash
k3s kubectl -n simplimei rollout status deploy/backend --timeout=120s
```

12. Saúde da aplicação: `/api/health/db` retorna 200.

Notas: backup/restore miram o overlay `prod` (o `local` usa `emptyDir` efêmero); dump manual legado (`pg_dump ... > backup-*.sql`) segue válido como fallback; alternativa em disaster recovery: snapshot do PVC `data-postgres-0` na StorageClass (quando suportado), sempre com o Postgres parado.

Backup da CA interna (material crítico — fora da VM e fora do Git): quem tem a `ca.key` pode emitir certificados confiáveis por 10 anos; perder o cluster (ou `kubectl delete -f cert-manager.yaml`, que apaga o namespace `cert-manager`) força nova root + reemissão de tudo + redistribuição do `.crt` ao time.

```bash
(umask 077 && k3s kubectl -n cert-manager get secret simplimei-root-ca -o yaml > simplimei-root-ca.secret.yaml)
# copie para o mesmo cofre offline do arquivo .env do backend; nunca distribua este arquivo a clientes
```

## Observabilidade

Stack no namespace `observability` (issue infra#1): Prometheus + Alertmanager + Grafana para métricas/alertas e Fluent Bit + Loki para logs. Arquitetura, versões, retenção e limites: `docs/observability.md`.

1. Instalação (idempotente — pode reexecutar; depois do bootstrap e, para TLS no Grafana, do cert-manager):

```bash
sudo provision/observability.sh   # ou defina KUBECONFIG com acesso ao cluster
```

2. Na primeira execução o script gera a senha do usuário `admin` do Grafana e a imprime uma única vez (guardar no cofre do time). Recuperar depois:

```bash
k3s kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

3. Acesso do time: `https://grafana.simplimei.lan` em outra máquina da LAN (entrada em `/etc/hosts` + root CA instalada — §TLS/HTTPS, passo 5). Alternativa local (sem DNS):

```bash
k3s kubectl -n observability port-forward svc/grafana 3000:3000
```

4. Verificação da stack (pods, PVCs e certificado do Grafana):

```bash
k3s kubectl -n observability get pods,pvc
k3s kubectl -n observability get certificate grafana-tls   # NotFound sem o §TLS instalado
```

5. Verificação das métricas (targets que devem estar `up`; `cert-manager` só existe se o §TLS foi instalado):

```bash
k3s kubectl -n observability port-forward svc/prometheus 9090:9090   # deixe em outro terminal
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job) \(.health)"'
```

6. Verificação dos logs (Loki pronto e streams chegando; consultas no Grafana → Explore → Loki):

```bash
k3s kubectl -n observability port-forward svc/loki 3100:3100   # deixe em outro terminal
curl -s localhost:3100/ready
curl -sG localhost:3100/loki/api/v1/labels
```

7. Entrega e resposta a alertas (I4): o Alertmanager envia para o webhook do Secret `alertmanager-webhook` (fora do Git). Matriz alerta→ação e limites: `docs/auto-remediation.md`.

7.1. Crie/atualize o Secret e aplique a stack (idempotente; sem `ALERT_WEBHOOK_URL` e sem Secret, o script falha rápido):

```bash
sudo ALERT_WEBHOOK_URL=<sua-url-real> provision/observability.sh
```

Não recrie o Secret com uma URL de exemplo quando ele já existe: `apply` sobrescreve a URL de produção.

7.2. Confirme que o Alertmanager montou o Secret (redija a URL antes de colar a evidência):

```bash
k3s kubectl -n observability exec deploy/alertmanager -- cat /etc/alertmanager/secrets/url
```

7.3. Em outro terminal, abra o port-forward:

```bash
k3s kubectl -n observability port-forward svc/alertmanager 9093:9093
```

7.4. Dispare um alerta sintético com TTL de 2 minutos:

```bash
curl -XPOST localhost:9093/api/v2/alerts -H 'Content-Type: application/json' \
  -d "[{\"labels\":{\"alertname\":\"TesteI4\",\"severity\":\"critical\"},\"annotations\":{\"summary\":\"teste I4\"},\"endsAt\":\"$(date -u -d '+2 min' +%Y-%m-%dT%H:%M:%SZ)\"}]"
```

7.5. Confirme o alerta ativo e, após o TTL, o resolved no destino (`send_resolved: true`) — a prova é a mensagem recebida, não o 200 do POST. O resolved chega no próximo `group_interval` (5 min), até ~6 min após o disparo; anote os timestamps das duas mensagens:

```bash
curl -s localhost:9093/api/v2/alerts
```

7.6. Ações manuais allowlistadas (dry-run por padrão; `--yes` para mutar):

```bash
k3s kubectl get certificate -A   # nome do objeto Certificate (não do Secret)
scripts/remediate.sh target-restart prometheus
scripts/remediate.sh cert-reissue simplimei/simplimei-tls
```

8. Mudanças de configuração (scrape/regras/Alertmanager/Loki/Fluent Bit/datasources): editar e rodar `sudo provision/observability.sh` — o script aplica e reinicia só os componentes cuja config mudou. Dashboards JSON recarregam sozinhos em até 30s (`updateIntervalSeconds`), sem restart. Se precisar reiniciar manualmente:

```bash
k3s kubectl -n observability rollout restart deployment/prometheus deployment/alertmanager deployment/loki deployment/grafana
k3s kubectl -n observability rollout restart daemonset/fluent-bit
```

9. Troubleshoot: pod não sobe ou dashboard/datasource ausente — logs dos componentes; painel vazio com `TargetDown` indica scrape quebrado (ver passo 5); "sem logs" no Loki, conferir o Fluent Bit e o volume `/var/log` do nó:

```bash
k3s kubectl -n observability logs ds/fluent-bit --tail=50
k3s kubectl -n observability logs deployment/grafana --tail=50
k3s kubectl -n observability logs deployment/prometheus --tail=50
```

10. Disco: a retenção protege o volume do nó (Prometheus 4 GB/15d; Loki 7d/compactor). Se o disco encher, o primeiro sintoma é o Loki/Prometheus reiniciando — ver `k3s kubectl -n observability get pvc` e os eventos do pod antes de aumentar os PVCs (a StorageClass `local-path` não expande).

## Operação (restart, logs, monitoramento, incidentes)

_(procedimento de restart testado em K3s `v1.37.2+k3s1` efêmero: `rollout restart` → `rollout status` OK, pod novo `Running 1/1`, logs acessíveis; evidências na issue Projeto-ES-2026-2-G1/.github#22)_

### Restart do backend

1. `k3s kubectl -n simplimei rollout restart deployment/backend`
2. `k3s kubectl -n simplimei rollout status deployment/backend --timeout=180s` — só retorna quando o pod novo está Ready (o antigo desliga depois).
3. Verificação: `k3s kubectl -n simplimei get pods -l app=backend` (novo `Running 1/1`, antigo some após `Terminating`).

### Logs

- `k3s kubectl -n simplimei logs deployment/backend --tail=100 -f` (tempo real)
- Pod que caiu: `k3s kubectl -n simplimei logs -l app=backend --previous --tail=100`

### Monitoramento

- `k3s kubectl -n simplimei get pods,svc,ingress` e `k3s kubectl get nodes`
- Métricas/dashboards: `docs/observability.md` (Grafana); alertas: `docs/auto-remediation.md`

### Incidentes

- Backend fora do ar: pods → logs → `rollout restart`; se persistir, volte à imagem anterior com `k3s kubectl -n simplimei rollout undo deployment/backend` **somente antes da V10** (ver §Rollout forward-only DPoP (V9/V10)). Com a V10 aplicada, undo de imagem é inválido — siga a política forward-only da mesma seção.
- Postgres: rotação de credenciais (§Banco de dados) e dump/restore (§Backup / Restore).
