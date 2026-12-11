# Runbook — SimpliMEI (infra)

> Manual operacional do ambiente em produção. Histórico do ambiente anterior: issue Projeto-ES-2026-2-G1/.github#52.

## Bootstrap

_(cluster K3s na VM)_

1. `sudo provision/bootstrap.sh` — instala o K3s pinado (`v1.37.2+k3s1`) e aguarda o nó ficar Ready; reexecutável (pula se a versão já estiver ativa).
2. Verificação: `k3s kubectl get nodes` (Ready) e `k3s kubectl get ingressclass` (traefik).

## Deploy

1. (uma vez) `k3s kubectl create namespace simplimei`
2. (uma vez; reexecutável — forma idempotente) `k3s kubectl -n simplimei create secret generic simplimei-backend --from-env-file='<arquivo.env>' --dry-run=client -o yaml | k3s kubectl apply -f -` — arquivo fora do Git, com as chaves:

   ```env
   SPRING_DATASOURCE_URL=jdbc:postgresql://postgres:5432/projeto_es
   SPRING_DATASOURCE_USERNAME=<USUARIO>
   SPRING_DATASOURCE_PASSWORD=<SENHA_FORTE>
   POSTGRES_USER=<USUARIO>
   POSTGRES_PASSWORD=<SENHA_FORTE>
   ```

   `POSTGRES_USER` deve ser igual a `SPRING_DATASOURCE_USERNAME` (o Postgres cria o usuário no primeiro boot com essas credenciais).

3. (uma vez) `k3s kubectl -n simplimei create secret docker-registry ghcr-pull --docker-server=ghcr.io --docker-username='<SEU-USUARIO-GITHUB>' --docker-password='<PAT-com-read:packages>' --dry-run=client -o yaml | k3s kubectl apply -f -` — o PAT precisa do escopo `read:packages`.
4. `scripts/deploy.sh prod` — valida o overlay, aplica e aguarda o rollout do postgres e do backend.
5. Verificação: `k3s kubectl -n simplimei get pods,svc,ingress`.

> Perfil Spring: somente o overlay `prod` define `SPRING_PROFILES_ACTIVE=prod` no container `backend` (patch strategic-merge em `k8s/overlays/prod/kustomization.yaml`, não vem do Secret). Os overlays `local` e `lab` mantêm o default `dev`. Efeito: em prod o backend emite logs em JSON (perfil `prod` do logback). Conferir sem exibir outros valores: `k3s kubectl kustomize k8s/overlays/prod | grep -A1 'name: SPRING_PROFILES_ACTIVE'` deve mostrar `value: prod`.

## Rollout forward-only DPoP (V9/V10/V11)

Promoção do backend com DPoP (issues #55 e #56; smoke de aceite #73) por **digest imutável**. As migrações `V9__create_devices_and_dpop_proof_jtis.sql`, `V10__bind_access_tokens_to_devices.sql` e `V11__change_bank_account_balances_to_numeric.sql` são todas exigidas no artefato de promoção (`BACKEND_COMMIT`): o gate (j) verifica o `ls-tree` e **falha (`exit != 0`)** se qualquer uma das três faltar (sinal de artefato errado) — nesse caso, pare. As três viajam no **mesmo artefato**: a V10 apaga todos os tokens existentes (`DELETE FROM access_tokens`) — o logout global é esperado — e torna `access_tokens.device_id` obrigatório; a V11 converte `bank_accounts.initial_balance`/`current_balance` para `NUMERIC`.

Este procedimento é **forward-only**: execute os gates na ordem e não pule nenhum. Procedimentos existentes são referenciados, não repetidos: TLS em §TLS / HTTPS, smoke DPoP em §DPoP (I21) (produção em §Produção (após #55/#56)) e backup/restore em §Backup / Restore. O aceite em VM depende de #55 (bootstrap) e é acompanhado em #56; o smoke que fecha #73 é o de §DPoP (I21) → §Produção (após #55/#56).

Execute **todos os blocos desta seção no mesmo shell**: eles reutilizam `BACKEND_COMMIT`, `EXPECTED_IMAGE`, `PGUSER`, `DUMP`, `PRE_V10_TOKEN`, `DPOP_KEY_FILE`, `CANARY_KEY_DIR`, `CANARY_JKT` e a função `canary_jkt`. Cada bloco dependente de variável começa com `: "${VAR:?mensagem}"` para falhar cedo se um gate anterior não tiver rodado. Os placeholders `<...>` devem ser substituídos antes de executar. Qualquer `exit` nestes blocos encerra o shell interativo e dispara o `trap` EXIT da chave canária (se (d2) já rodou); nesse caso recomece de (a) e, se já passou de (e), escale o backend de volta antes de recapturar o token em (d2).

Execute o bloco abaixo **antes do gate (a)** — é obrigatório para todo o rollout: com `set -euo pipefail`, qualquer comando que falhar aborta o shell (dispara o `trap` EXIT da chave canária se (d2) já rodou) — recomece de (a) conforme a instrução acima; variáveis vazias ou stale de um passo falho não devem seguir para os gates seguintes.

```bash
set -euo pipefail
```

### Gates obrigatórios (em ordem)

- [ ] **(a) Registrar a identidade do artefato.** Registre na issue de acompanhamento (#56) o commit da infra, o commit-fonte do backend, o `EXPECTED_IMAGE` obtido **de forma independente** do overlay (registry/CI) e o último `LAST_KNOWN_GOOD`. O artefato é construído e publicado pelo CI do backend a partir de `BACKEND_COMMIT`; promova o digest publicado, nunca uma tag mutável.

  ```bash
  INFRA_COMMIT="$(git rev-parse HEAD)"                 # repo infra (não o worktree de docs)
  BACKEND_COMMIT="$(git -C '<backend>' rev-parse origin/dev)"
  BACKEND_SHORT="$(git -C '<backend>' rev-parse --short=7 "$BACKEND_COMMIT")"
  LAST_KNOWN_GOOD="$(k3s kubectl -n simplimei get deploy backend \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="backend")].image}')"
  # Publicador do tag commit-sufixado: o CI do BACKEND
  # (backend/.github/workflows/push-ghcr.yaml:57-65) publica `dev` e o short-SHA
  # puro (7 chars) em ghcr.io/projeto-es-2026-2-g1/backend. O CI da INFRA publica
  # `dev-<infra-sha>` no mesmo caminho e ambos escrevem `dev` mutável — NUNCA
  # promova `dev`.
  TAG_REVISION="$BACKEND_SHORT"
  docker buildx imagetools inspect "ghcr.io/projeto-es-2026-2-g1/backend:$TAG_REVISION" \
    --format '{{.Manifest.Digest}}'
  EXPECTED_IMAGE="ghcr.io/projeto-es-2026-2-g1/backend@sha256:<DIGEST-REVISADO>"
  ```

  `--format '{{.Manifest.Digest}}'` imprime `sha256:...` sem aspas JSON, pronto para compor o `EXPECTED_IMAGE`. `TAG_REVISION` é o short-SHA puro de 7 caracteres de `BACKEND_COMMIT`, publicado pelo CI do backend; o CI da infra usa `dev-<infra-sha>` no mesmo caminho. Registre `BACKEND_COMMIT`, o tag e o digest usados; o tag móvel `dev` (escrito pelos dois pipelines) nunca serve para promoção. A imagem publicada pelo CI do backend é single-arch/alpine (diferente da evidência anterior em ubuntu), então o formato do `imageID` precisa ser registrado no ensaio (b) para conferência em (i).

  Neste PR de docs o pin do overlay permanece o `LAST_KNOWN_GOOD` (ainda não há artefato DPoP revisado); a troca do pin para `EXPECTED_IMAGE` faz parte do commit de promoção revisado, não deste PR.

- [ ] **(b) Ensaiar em ambiente não produtivo com o mesmo digest.** Ensaio **obrigatório** com o artefato exato (`EXPECTED_IMAGE`) e tokens realistas (usuário dedicado, login DPoP de verdade — não simule nem contorne autenticação). Rode a matriz de §DPoP (I21) até `0 FAIL` e guarde a evidência sanitizada. Ensaio com rebuild local (digest diferente) não conta.

  ```bash
  : "${EXPECTED_IMAGE:?defina no gate (a)}"
  docker pull "$EXPECTED_IMAGE"
  # O overlay lab usa imagePullPolicy: Never: retague o digest exato e importe no k3d
  # (equivalente ao §DPoP (I21), passo 2).
  docker tag "$EXPECTED_IMAGE" backend-ci-local:73 \
    || { echo "docker tag por digest não suportado neste Docker; atualize o Docker ou faça pull+tag por ID" >&2; exit 1; }
  k3d image import backend-ci-local:73 -c dpop-lab
  ```

  No cluster do ensaio (mesmo contexto do §DPoP (I21), passo 2), registre `installed_rank, version, checksum` de V9/V10/V11 e o **formato do `imageID`** do pod (índice multi-arquitetura vs digest da plataforma) para comparar em (j) e (i):

  ```bash
  kubectl -n simplimei exec statefulset/postgres -- psql -U projeto_es -d projeto_es -c \
    "SELECT installed_rank, version, checksum FROM flyway_schema_history WHERE version IN ('9','10','11') ORDER BY installed_rank;"
  # Registro consumido pelo gate (j): versão|success|checksum, na ordem de aplicação.
  # A concatenação version||'|'||success||'|'||checksum renderiza success como
  # "true"/"false" no PG16 (cast bool→text da concatenação), enquanto a coluna
  # booleana isolada aparece como "t"/"f" no psql. Por isso o awk do gate (j) espera
  # "true" (reproduzido em PG 16.15/16.16: 9|true|123) — não trocar por "t" nem
  # envolver em CASE.
  FLYWAY_ENSAIO="$(kubectl -n simplimei exec statefulset/postgres -- psql -U projeto_es -d projeto_es -tAc \
    "SELECT version||'|'||success||'|'||checksum FROM flyway_schema_history WHERE version IN ('9','10','11') ORDER BY installed_rank;")"
  printf '%s\n' "$FLYWAY_ENSAIO"
  kubectl -n simplimei get pod -l app=backend -o jsonpath='{.items[0].status.containerStatuses[0].imageID}{"\n"}'
  ```

- [ ] **(c) Compatibilidade de clientes e comunicação da janela de logout.** A V10 invalida **todos** os tokens (logout global). Avise a janela com antecedência e confirme que os clientes usam DPoP e voltam a autenticar após o deploy. Registre a comunicação em #56. Pré-requisito: o usuário dedicado de smoke existe em produção e as credenciais estão no cofre (não no Git; ver §DPoP → Produção após #55/#56) — ele é usado em (d2) e no smoke de (k).

- [ ] **(d) Go/no-go de TLS, DPoP e relógio (NTP).** Aborte o rollout antes de (e) se qualquer um falhar.

  ```bash
  # /api/health = ingress/TLS/liveness estática; /api/health/db = probe de DB.

  # 1) NTP sincronizado: assert exato após trim (fail-closed).
  gate_d_ntp_sync="$(timedatectl show --property=NTPSynchronized --value)" || exit 1
  gate_d_ntp_sync="${gate_d_ntp_sync#"${gate_d_ntp_sync%%[![:space:]]*}"}"
  gate_d_ntp_sync="${gate_d_ntp_sync%"${gate_d_ntp_sync##*[![:space:]]}"}"
  [ "$gate_d_ntp_sync" = "yes" ] || { echo "erro: NTPSynchronized='$gate_d_ntp_sync' (exigido yes)" >&2; exit 1; }

  # 2) Offset em µs, inteiro e limitado a ±1000000 (fail-closed).
  #    Fonte primária: `timedatectl timesync-status` (no systemd 255 o
  #    `timedatectl show-timesync --property=OffsetUSec` volta vazio/rc0).
  #    Fallback: `chronyc tracking`, preferindo "Last offset" (com sinal) a
  #    "System time" (magnitude). A conversão é aritmética inteira de string
  #    (sem float/awk), com truncamento para zero.
  is_signed_integer() {
    local gate_d_v="${1:-}"
    case "$gate_d_v" in
      -[0-9]*) case "${gate_d_v#-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac ;;
      [0-9]*) case "$gate_d_v" in *[!0-9]*) return 1 ;; *) return 0 ;; esac ;;
      *) return 1 ;;
    esac
  }
  gate_d_unit_to_us() {
    case "${1:-}" in
      us|µs) printf '1' ;;
      ms) printf '1000' ;;
      s) printf '1000000' ;;
      min) printf '60000000' ;;
      *) return 1 ;;
    esac
  }
  gate_d_parse_offset() {
    # $1 = valor com unidade (ex.: -77.375ms, 1.000001s, -1000000us)
    local gate_d_val="${1:-}" gate_d_sign gate_d_int gate_d_frac gate_d_unit
    local gate_d_factor gate_d_pow gate_d_i gate_d_fi gate_d_total
    # format_timespan(0) do systemd renderiza "0" (sem unidade): aceita apenas
    # 0/-0/+0 como zero exato; qualquer outro formato sem unidade segue inválido.
    case "$gate_d_val" in
      0|-0|+0) gate_d_offset_us=0; return 0 ;;
    esac
    if [[ ! "$gate_d_val" =~ ^(-?)([0-9]+)(\.([0-9]+))?(us|µs|ms|s|min)$ ]]; then
      return 1
    fi
    gate_d_sign="${BASH_REMATCH[1]}"
    gate_d_int="${BASH_REMATCH[2]}"
    gate_d_frac="${BASH_REMATCH[4]}"
    gate_d_unit="${BASH_REMATCH[5]}"
    [ "${#gate_d_int}" -le 9 ] || return 1
    [ "${#gate_d_frac}" -le 9 ] || return 1
    gate_d_factor="$(gate_d_unit_to_us "$gate_d_unit")" || return 1
    gate_d_total=$(( 10#$gate_d_int * gate_d_factor ))
    if [ -n "$gate_d_frac" ]; then
      gate_d_pow=1; gate_d_i=0
      while [ "$gate_d_i" -lt "${#gate_d_frac}" ]; do
        gate_d_pow=$(( gate_d_pow * 10 )); gate_d_i=$(( gate_d_i + 1 ))
      done
      gate_d_fi=$(( 10#$gate_d_frac ))
      gate_d_total=$(( gate_d_total + gate_d_fi * gate_d_factor / gate_d_pow ))
    fi
    [ "$gate_d_sign" = "-" ] && gate_d_total=$(( -gate_d_total ))
    gate_d_offset_us="$gate_d_total"
    return 0
  }

  gate_d_offset_us=""
  gate_d_timesync_raw="$(LC_ALL=C timedatectl timesync-status 2>/dev/null)" || gate_d_timesync_raw=""
  if [ -n "$gate_d_timesync_raw" ]; then
    gate_d_offset_value="$(printf '%s\n' "$gate_d_timesync_raw" | sed -n 's/^[[:space:]]*Offset:[[:space:]]*//p' | head -n 1 | sed 's/[[:space:]]*$//')"
    # systemd prefixa offset positivo com "+" (ex.: "+316us"); normaliza para o
    # token exigido ^-?[0-9]+(\.[0-9]+)?(us|µs|ms|s|min)$.
    gate_d_offset_value="${gate_d_offset_value#+}"
    if [ -n "$gate_d_offset_value" ] && gate_d_parse_offset "$gate_d_offset_value"; then :; else gate_d_offset_us=""; fi
  fi
  if [ -z "$gate_d_offset_us" ]; then
    gate_d_chrony_raw="$(LC_ALL=C chronyc tracking 2>/dev/null)" || gate_d_chrony_raw=""
    gate_d_chrony_value="$(printf '%s\n' "$gate_d_chrony_raw" | awk '
      /^[[:space:]]*Last offset[[:space:]]*:/ {
        for (i = 1; i <= NF; i++) { if ($i ~ /^[+-]?[0-9]+(\.[0-9]+)?$/) { print $i; exit } }
      }')"
    if [ -z "$gate_d_chrony_value" ]; then
      gate_d_chrony_value="$(printf '%s\n' "$gate_d_chrony_raw" | awk '
        /^[[:space:]]*System time[[:space:]]*:/ {
          for (i = 1; i <= NF; i++) { if ($i ~ /^[+-]?[0-9]+(\.[0-9]+)?$/) { print $i; exit } }
        }')"
    fi
    gate_d_chrony_value="${gate_d_chrony_value#+}"
    if [ -n "$gate_d_chrony_value" ] && gate_d_parse_offset "${gate_d_chrony_value}s"; then :; else gate_d_offset_us=""; fi
  fi
  is_signed_integer "$gate_d_offset_us" || { echo 'erro: offset de relógio indisponível/inválido (timedatectl timesync-status e chronyc)' >&2; exit 1; }
  { [ "$gate_d_offset_us" -ge -1000000 ] && [ "$gate_d_offset_us" -le 1000000 ]; } || { echo "erro: offset ${gate_d_offset_us}µs fora de ±1000000" >&2; exit 1; }

  # 3) Sandwich de relógio host→pod: sanidade (mesmo nó compartilha o kernel),
  #    não é prova de NTP. Cada captura é checada e digit-guarded antes da conta.
  gate_d_t0="$(date -u +%s)" || exit 1
  case "$gate_d_t0" in ''|*[!0-9]*) echo 'erro: T0 inválido' >&2; exit 1 ;; esac
  gate_d_tpod="$(k3s kubectl -n simplimei exec deploy/backend -- date -u +%s)" || exit 1
  case "$gate_d_tpod" in ''|*[!0-9]*) echo 'erro: TPOD inválido' >&2; exit 1 ;; esac
  gate_d_t1="$(date -u +%s)" || exit 1
  case "$gate_d_t1" in ''|*[!0-9]*) echo 'erro: T1 inválido' >&2; exit 1 ;; esac
  { [ "$gate_d_tpod" -ge $((10#$gate_d_t0 - 2)) ] && [ "$gate_d_tpod" -le $((10#$gate_d_t1 + 2)) ]; } || { echo "erro: relógio do pod fora de [T0-2,T1+2] (T0=$gate_d_t0 TPOD=$gate_d_tpod T1=$gate_d_t1)" >&2; exit 1; }

  # 4) TLS + endpoints: compara o par exato "http_code ssl_verify_result".
  gate_d_health_out="$(curl -qsS --max-time 10 --cacert '<root-ca>' -o /dev/null -w '%{http_code} %{ssl_verify_result}' "https://<HOST>/api/health")" || exit 1
  [ "$gate_d_health_out" = "200 0" ] || { echo "erro: /api/health (ingress/TLS/liveness estática)='$gate_d_health_out' (exigido '200 0')" >&2; exit 1; }
  gate_d_health_db_out="$(curl -qsS --max-time 10 --cacert '<root-ca>' -o /dev/null -w '%{http_code} %{ssl_verify_result}' "https://<HOST>/api/health/db")" || exit 1
  [ "$gate_d_health_db_out" = "200 0" ] || { echo "erro: /api/health/db (probe de DB)='$gate_d_health_db_out' (exigido '200 0')" >&2; exit 1; }
  printf 'NTPSynchronized=%s offset=%sµs health=%s db=%s\n' "$gate_d_ntp_sync" "$gate_d_offset_us" "$gate_d_health_out" "$gate_d_health_db_out"

  unset -f is_signed_integer gate_d_unit_to_us gate_d_parse_offset 2>/dev/null || true
  unset gate_d_ntp_sync gate_d_timesync_raw gate_d_offset_value gate_d_chrony_raw gate_d_chrony_value gate_d_offset_us gate_d_t0 gate_d_tpod gate_d_t1 gate_d_health_out gate_d_health_db_out 2>/dev/null || true
  ```

  DPoP valida `iat`/`exp`: NTP não sincronizado ou relógio divergente quebra a prova. Confirme também que o ensaio DPoP de (b) passou. O sandwich `date` host→pod é apenas **sanidade** (no single-node o pod compartilha o relógio do kernel do host); ele **não** prova sincronização NTP — a prova é `NTPSynchronized=yes` e o offset dentro de ±1 s. O `GET /api/health/db` só passa se a imagem **atualmente em execução** já servir essa rota: um `404` ali significa parar e conferir qual imagem está no ar (este gate não troca imagem).

- [ ] **(d2) Capturar o token canário do usuário dedicado, antes do scale-to-0.** Faça o login DPoP real do usuário de smoke e guarde o token **somente em memória** e a chave privada apenas em arquivo temporário `0600` fora do Git. Este token será rejeitado pela V10 em (k). O canário reusa o helper de prova do smoke (`scripts/dpop-proof-raw.mjs`, §DPoP (I21)) apenas no caminho ensaiado em (b); não substitui a matriz de smoke.

  ```bash
  : "${SMOKE_USER:?defina com o identificador do usuário dedicado (cofre)}"
  : "${SMOKE_PASS:?defina com a senha do usuário dedicado (cofre)}"
  CANARY_KEY_DIR="$(mktemp -d)"
  export DPOP_KEY_FILE="$CANARY_KEY_DIR/canary-key.json"   # chave efêmera, fora do Git
  trap '[ -n "${CANARY_KEY_DIR:-}" ] && rm -rf "$CANARY_KEY_DIR"' EXIT
  canary_jkt() {
    node -e 'const fs=require("fs"),c=require("crypto");const j=JSON.parse(fs.readFileSync(process.env.DPOP_KEY_FILE,"utf8"));process.stdout.write(c.createHash("sha256").update(JSON.stringify({crv:j.crv,kty:j.kty,x:j.x,y:j.y})).digest("base64url"))'
  }
  PROOF_LOGIN="$(node scripts/dpop-proof-raw.mjs POST "https://<HOST>/api/auth/login")"
  CANARY_JKT="$(canary_jkt)"   # jkt (RFC 7638) da chave, conferido em (k)
  # Credenciais só por stdin (NUL-delimited) para um serializador estático: nunca em argv.
  LOGIN_JSON="$(printf '%s\0' "$SMOKE_USER" "$SMOKE_PASS" | node -e '
    const values = [];
    let value = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", chunk => {
      value += chunk;
      let index;
      while ((index = value.indexOf("\0")) !== -1) {
        values.push(value.slice(0, index));
        value = value.slice(index + 1);
      }
    });
    process.stdin.on("end", () => process.stdout.write(JSON.stringify({ identifier: values[0], password: values[1] })));
  ')"
  # Cabeçalhos em arquivo de config curl (subshell umask 077) no diretório da chave (0700): prova fora de argv.
  (umask 077; printf 'header = "DPoP: %s"\nheader = "Content-Type: application/json"\n' \
    "$PROOF_LOGIN" > "$CANARY_KEY_DIR/login-curl.conf")
  PRE_V10_TOKEN="$(printf '%s' "$LOGIN_JSON" | curl -sS --cacert '<root-ca>' \
    --config "$CANARY_KEY_DIR/login-curl.conf" \
    --data @- "https://<HOST>/api/auth/login" | jq -er '.token')"
  unset LOGIN_JSON
  [ -n "$PRE_V10_TOKEN" ] || { echo 'login canário não retornou token' >&2; exit 1; }
  ```

  O token é opaco e fica só na variável `PRE_V10_TOKEN`; a senha vai ao `curl` por stdin (não por argv) e a prova vai por arquivo de config curl dentro de `$CANARY_KEY_DIR` (também fora de argv). A chave fica em `$CANARY_KEY_DIR` (`0600`) e é removida em (k) (ou pelo `trap` se o shell sair). **Caveat de idle-timeout:** `access-token.idle-timeout` é `PT30M` (`application.yml`). Se o intervalo entre a captura e (k) puder passar de 30 min **e** (j) não confirmar a V10 aplicada, um token expirado também daria "invalid access token" (falso positivo) — recapture via novo login antes do deploy nesse caso.

- [ ] **(e) Escalar o backend para 0 e confirmar que não há writers.** Espere a terminação e zero sessões de aplicação antes do backup final.

  ```bash
  k3s kubectl -n simplimei scale deploy/backend --replicas=0 || exit 1
  k3s kubectl -n simplimei wait --for=delete pod -l app=backend --timeout=120s || exit 1
  k3s kubectl -n simplimei get pods -l app=backend || exit 1   # deve listar nenhum pod
  PGUSER="$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)" || exit 1
  [ -n "$PGUSER" ] || { echo 'erro: PGUSER vazio' >&2; exit 1; }
  ACTIVE_SESSIONS="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT count(*) FROM pg_stat_activity WHERE datname='projeto_es' AND backend_type='client backend' AND state <> 'idle' AND pid <> pg_backend_pid();")" || { echo 'erro: consulta de sessões ativas falhou' >&2; exit 1; }
  case "$ACTIVE_SESSIONS" in
    ''|*[!0-9]*) echo 'erro: contagem de sessões ativas não é inteiro' >&2; exit 1 ;;
  esac
  [ "$ACTIVE_SESSIONS" = "0" ] || { echo "erro: $ACTIVE_SESSIONS sessão(ões) ativa(s) (exigido zero)" >&2; exit 1; }
  printf 'sessões ativas: %s\n' "$ACTIVE_SESSIONS"
  ```

  O resultado deve ser `0` (o valor observado é impresso como evidência): qualquer valor não-zero indica sessão ativa (aplicação ou operador) e o gate **aborta**. A SQL exclui três casos: `backend_type='client backend'` exclui o autovacuum (que tem `backend_type` próprio); `state <> 'idle'` descarta conexões ociosas; e `pid <> pg_backend_pid()` exclui a própria sessão do `psql` desta consulta (senão ela se contaria). `pg_dump` e sessões de operador aparecem como `client backend` ativos — aguarde terminarem antes do backup final. Assim como no teste de `rollout undo` documentado em `docs/auto-remediation.md`, a checagem não é atômica (TOCTOU): um novo writer ou sessão de operador pode conectar entre o assert de zero e o backup do gate (f) — reconfirme o zero imediatamente antes do backup.

- [ ] **(f) Backup final com prefixo preservado, sha256 off-host e restore isolado cronometrado.** Use um prefixo dedicado (não entra na rotação dos backups agendados `backup-projeto_es-*`) e confirme o mesmo sha256 no host e no destino off-host.

  ```bash
  BACKUP_REMOTE='user@host:/caminho/backups'   # operador substitui (sem <>)
  case "$BACKUP_REMOTE" in
    ''|*'<'*|*'>'*) echo 'erro: BACKUP_REMOTE vazio ou com placeholder <>' >&2; exit 1 ;;
    *:*) : ;;
    *) echo 'erro: BACKUP_REMOTE sem ":" (formato user@host:/caminho)' >&2; exit 1 ;;
  esac
  REMOTE_HOST="${BACKUP_REMOTE%%:*}"
  REMOTE_PATH="${BACKUP_REMOTE#*:}"
  REMOTE_PATH="${REMOTE_PATH%/}"
  [ -n "$REMOTE_HOST" ] && [ -n "$REMOTE_PATH" ] \
    || { echo 'erro: host ou caminho remoto vazio em BACKUP_REMOTE' >&2; exit 1; }
  sudo BACKUP_PREFIX=pre-dpop-v10 BACKUP_DIR=/var/backups/simplimei-postgres \
    BACKUP_REMOTE="$BACKUP_REMOTE" scripts/backup-postgres.sh || exit 1
  DUMP="$(ls -1t /var/backups/simplimei-postgres/pre-dpop-v10-*.sql 2>/dev/null | head -n1 || true)"
  [ -f "$DUMP" ] || { echo "erro: dump não encontrado (DUMP='$DUMP')" >&2; exit 1; }
  LOCAL_RAW="$(sha256sum -- "$DUMP")" || { echo 'erro: sha256sum local falhou' >&2; exit 1; }
  LOCAL_SHA="${LOCAL_RAW%% *}"
  case "$LOCAL_SHA" in
    ''|*[!0-9a-f]*) echo "erro: hash local inválido (não é 64 lowerhex): '$LOCAL_SHA'" >&2; exit 1 ;;
  esac
  [ "${#LOCAL_SHA}" -eq 64 ] || { echo "erro: hash local inválido (não tem 64 hex): '$LOCAL_SHA'" >&2; exit 1; }
  printf '%s  %s\n' "$LOCAL_SHA" "$DUMP" | tee "$DUMP.sha256" >/dev/null \
    || { echo 'erro: gravação do sidecar .sha256 falhou' >&2; exit 1; }
  REMOTE_FILE="$REMOTE_PATH/$(basename -- "$DUMP")"
  REMOTE_RAW="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$REMOTE_HOST" sha256sum -- "$REMOTE_FILE")" \
    || { echo "erro: sha256sum off-host falhou ($REMOTE_HOST:$REMOTE_FILE)" >&2; exit 1; }
  REMOTE_SHA="${REMOTE_RAW%% *}"
  printf 'host:   %s\nremoto: %s:%s\nlocal:  %s\nremoto: %s\n' \
    "$DUMP" "$REMOTE_HOST" "$REMOTE_FILE" "$LOCAL_SHA" "$REMOTE_SHA"
  case "$REMOTE_SHA" in
    ''|*[!0-9a-f]*) echo "erro: hash off-host inválido (não é 64 lowerhex): '$REMOTE_SHA'" >&2; exit 1 ;;
  esac
  [ "${#REMOTE_SHA}" -eq 64 ] || { echo "erro: hash off-host inválido (não tem 64 hex): '$REMOTE_SHA'" >&2; exit 1; }
  [ "$LOCAL_SHA" = "$REMOTE_SHA" ] || { echo 'erro: sha256 local e off-host divergem' >&2; exit 1; }
  printf 'sha256 local == off-host: %s\n' "$LOCAL_SHA"
  ```

  O comando remoto assume `sha256sum` GNU no host de destino e caminho sem espaços/aspas; ajuste o `ssh`/ferramenta se o off-host não for GNU. A separação de `BACKUP_REMOTE` assume `user@host:/caminho` sem `user:senha` e com hostname/alias (ou IPv4); literais IPv6 entre colchetes, como `user@[2001:db8::1]:/backups`, **não** são suportados pela separação — use um alias `Host` no `ssh_config`.

  Faça um **restore real cronometrado** do dump em um banco **isolado/descartável** (sem tráfego) e registre a duração. `scripts/restore-postgres.sh` mira **produção** e não serve para este ensaio; use `psql` direto num banco scratch, com transação única e `ON_ERROR_STOP`:

  ```bash
  : "${DUMP:?o comando de backup acima (mesmo gate) não definiu DUMP — rode-o antes do restore}"
  : "${PGUSER:?defina no gate (e)}"
  # Limpeza de sobras de ensaios anteriores ANTES de medir o espaço livre.
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d postgres -c 'DROP DATABASE IF EXISTS dpop_restore_check WITH (FORCE);'
  DUMP_BYTES="$(stat -c '%s' "$DUMP")"
  # Dump SQL puro expande ao restaurar: estimativa de 1–3× o tamanho no disco, reserve 3×.
  NEED_BYTES=$((3 * DUMP_BYTES))
  AVAIL_BYTES="$(k3s kubectl -n simplimei exec statefulset/postgres -- df -PB1 /var/lib/postgresql/data | awk 'NR==2{print $4}')"
  [ -n "$AVAIL_BYTES" ] && [ "$AVAIL_BYTES" -gt "$NEED_BYTES" ] \
    || { echo "espaço livre no PVC insuficiente: dump=$DUMP_BYTES bytes, necessário~$NEED_BYTES (3x), livre=$AVAIL_BYTES bytes" >&2; exit 1; }
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d postgres -c 'CREATE DATABASE dpop_restore_check;'
  restore_rc=0
  time {
    k3s kubectl -n simplimei exec -i statefulset/postgres -- \
      psql -U "$PGUSER" -d dpop_restore_check --single-transaction -v ON_ERROR_STOP=1 < "$DUMP" || restore_rc=$?
  }
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d dpop_restore_check -c '\dt' || true
  # Limpeza mesmo em falha; WITH (FORCE) (PG 13+) encerra sessões remanescentes no banco scratch.
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d postgres -c 'DROP DATABASE IF EXISTS dpop_restore_check WITH (FORCE);' || true
  [ "$restore_rc" -eq 0 ] || { echo "restore isolado falhou (rc=$restore_rc)" >&2; exit "$restore_rc"; }
  ```

  `pg_restore --list` não se aplica a um dump SQL puro; quando usado, é apenas suplementar — não substitui o restore isolado. Procedimento geral: §Backup / Restore.

- [ ] **(g) Gate de render antes de aplicar.** Confirme exatamente **1** ocorrência da imagem de backend no render e que ela é `EXPECTED_IMAGE`.

  ```bash
  : "${EXPECTED_IMAGE:?defina no gate (a)}"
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
  : "${EXPECTED_IMAGE:?defina no gate (a)}"
  DEPLOY_IMAGE="$(k3s kubectl -n simplimei get deploy backend -o jsonpath='{.spec.template.spec.containers[?(@.name=="backend")].image}')"
  [ "$DEPLOY_IMAGE" = "$EXPECTED_IMAGE" ] || { echo "Deployment image=$DEPLOY_IMAGE != $EXPECTED_IMAGE" >&2; exit 1; }

  POD_IMAGE_ID="$(k3s kubectl -n simplimei get pods -l app=backend --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{" "}{.status.containerStatuses[0].imageID}{"\n"}{end}' \
    | awk '$1=="true" {print $2; exit}')"
  [ -n "$POD_IMAGE_ID" ] || { echo 'nenhum pod Running/Ready com imageID (pod ausente ou não pronto)' >&2; exit 1; }

  EXPECTED_DIGEST="${EXPECTED_IMAGE##*@}"
  POD_DIGEST="${POD_IMAGE_ID##*@}"
  if [ "$POD_DIGEST" != "$EXPECTED_DIGEST" ]; then
    # Multi-arquitetura: EXPECTED_IMAGE pode ser o digest do índice (manifest list)
    # e o pod reportar o digest da plataforma. Confirme no nó pelo método de
    # §DPoP (I21), passo 5 (crictl inspecti x imageID do pod) — não presuma o formato.
    NODE_DIGEST="$(sudo crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
      inspecti -o json "$EXPECTED_IMAGE" 2>/dev/null | jq -r '.status.id // empty')"
    if [ -n "$NODE_DIGEST" ] && [ "${NODE_DIGEST##*@}" = "$POD_DIGEST" ]; then
      echo "imageID confere com o digest de plataforma resolvido no nó." >&2
    else
      echo "imageID do pod ($POD_IMAGE_ID) não confere com $EXPECTED_IMAGE nem com o ID resolvido no nó ($NODE_DIGEST)." >&2
      echo "Instale o crictl conforme §DPoP (I21), passo 5, confirme o ID no nó e registre o formato observado em (b)." >&2
      exit 1
    fi
  fi

  STATUS_LINE="$(k3s kubectl -n simplimei get deploy backend \
    -o jsonpath='{.metadata.generation} {.status.observedGeneration} {.status.updatedReplicas} {.status.availableReplicas} {.spec.replicas}')"
  [ -n "$STATUS_LINE" ] || { echo 'status do deployment vazio' >&2; exit 1; }
  read -r -a STATUS_FIELDS <<< "$STATUS_LINE"
  [ "${#STATUS_FIELDS[@]}" -eq 5 ] || { echo "status inesperado (esperados 5 campos): $STATUS_LINE" >&2; exit 1; }
  GEN="${STATUS_FIELDS[0]}"; OBS="${STATUS_FIELDS[1]}"; UPD="${STATUS_FIELDS[2]}"; AVAIL="${STATUS_FIELDS[3]}"; DESIRED="${STATUS_FIELDS[4]}"
  [ "$GEN" = "$OBS" ]      || { echo "generation=$GEN != observedGeneration=$OBS" >&2; exit 1; }
  [ "$UPD" = "$DESIRED" ]  || { echo "updatedReplicas=$UPD != desired=$DESIRED" >&2; exit 1; }
  [ "$AVAIL" = "$DESIRED" ] || { echo "availableReplicas=$AVAIL != desired=$DESIRED" >&2; exit 1; }
  ```

  A identidade é o `imageID` do runtime CRI, não o digest do Docker config. Se o `imageID` não terminar no digest do `EXPECTED_IMAGE`, pode ser índice multi-arquitetura versus digest da plataforma: confirme no nó pelo método de §DPoP (I21), passo 5, e registre o formato observado no ensaio (b). Não trate comportamento do CRI como garantido.

- [ ] **(j) Verificar Flyway (todas as migrações esperadas do BACKEND_COMMIT) e o schema.** Exija V9, V10 e V11 no artefato de promoção (`BACKEND_COMMIT`): o bloco abaixo imprime o `ls-tree` e **falha (`exit != 0`)** se qualquer uma das três não estiver presente — se falhar, pare (sinal de artefato errado). Todas devem ter `success=true`, na ordem, com os mesmos checksums do ensaio (b) e **zero** falhas. Confira a lista de migrações esperadas do commit:

  ```bash
  : "${BACKEND_COMMIT:?defina no gate (a)}"
  BACKEND_MIGRATIONS="$(git -C '<backend>' ls-tree -r --name-only "$BACKEND_COMMIT" src/main/resources/db/migration/)"
  printf '%s\n' "$BACKEND_MIGRATIONS"
  for migration in \
    V9__create_devices_and_dpop_proof_jtis.sql \
    V10__bind_access_tokens_to_devices.sql \
    V11__change_bank_account_balances_to_numeric.sql; do
    if ! printf '%s\n' "$BACKEND_MIGRATIONS" | awk -v want="$migration" '{ n=split($0, p, "/"); if (p[n] == want) found=1 } END { exit !found }'; then
      echo "erro: migração obrigatória ausente no BACKEND_COMMIT $BACKEND_COMMIT: $migration" >&2
      exit 1
    fi
  done
  PGUSER="$(k3s kubectl -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)"
  k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c \
    "SELECT installed_rank, version, success, checksum FROM flyway_schema_history WHERE version IN ('9','10','11') ORDER BY installed_rank;"
  : "${FLYWAY_ENSAIO:?defina no gate (b)}"
  # Assertiva fail-closed (não apenas imprime): mesma string do ensaio (b) cobre
  # presença/ordem/success/checksum; qualquer divergência aborta o gate.
  FLYWAY_ATUAL="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -tAc \
    "SELECT version||'|'||success||'|'||checksum FROM flyway_schema_history WHERE version IN ('9','10','11') ORDER BY installed_rank;")"
  printf 'ensaio (b):\n%s\nprodução (j):\n%s\n' "$FLYWAY_ENSAIO" "$FLYWAY_ATUAL"
  # Forma exata independente do ensaio: exatamente 3 linhas, em ordem
  # 9|true|checksum, 10|true|checksum, 11|true|checksum (checksum pode ser
  # negativo — apenas não-vazio). Sem isto, ensaio e produção vazios
  # passariam na igualdade abaixo. O "true" vem do cast bool→text da
  # concatenação no PG16 (coluna booleana isolada sairia "t"); ver gate (b).
  if [ -z "$FLYWAY_ATUAL" ]; then
    echo 'erro: Flyway vazio — esperadas exatamente 3 linhas (9|true|checksum, 10|true|checksum, 11|true|checksum)' >&2
    exit 1
  fi
  if ! printf '%s\n' "$FLYWAY_ATUAL" | awk -F'|' '
      $1 != (NR == 1 ? "9" : NR == 2 ? "10" : NR == 3 ? "11" : "") || $2 != "true" || $3 == "" || NF != 3 { bad=1 }
      END { exit (bad || NR != 3) }'; then
    echo 'erro: Flyway fora do formato exato — esperadas exatamente 3 linhas em ordem (9|true|checksum, 10|true|checksum, 11|true|checksum)' >&2
    exit 1
  fi
  if [ "$FLYWAY_ATUAL" != "$FLYWAY_ENSAIO" ]; then
    echo 'erro: Flyway diverge do ensaio (b) — versões/ordem/success/checksum' >&2
    diff <(printf '%s\n' "$FLYWAY_ENSAIO") <(printf '%s\n' "$FLYWAY_ATUAL") >&2 || true
    exit 1
  fi
  FALHAS="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -tAc \
    "SELECT count(*) FROM flyway_schema_history WHERE success = false;")"
  [ "$FALHAS" = "0" ] || { echo "erro: Flyway com $FALHAS migração(ões) success=false (exigido zero)" >&2; exit 1; }
  ```

  Antes de classificar o estado, exija **lista vazia** (nenhuma migração/DML de V9/V10/V11 em andamento — `access_tokens`, `bank_accounts`, `devices`, `dpop_proof_jtis`):

  ```bash
  : "${PGUSER:?defina no gate (e)}"
  INFLIGHT="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT pid, state, query FROM pg_stat_activity WHERE datname='projeto_es' AND pid <> pg_backend_pid() AND state <> 'idle' AND (query ILIKE '%access_tokens%' OR query ILIKE '%bank_accounts%' OR query ILIKE '%devices%' OR query ILIKE '%dpop_proof_jtis%') AND query !~* 'pg_constraint|information_schema|pg_indexes|pg_stat_activity';")" || { echo 'erro: consulta de sessões em andamento falhou' >&2; exit 1; }
  [ -z "$INFLIGHT" ] || printf 'sessões em andamento:\n%s\n' "$INFLIGHT" >&2
  case "$(printf '%s' "$INFLIGHT" | tr -d '[:space:]')" in
    '') : ;;
    *) echo 'erro: há migração/DML de V9/V10/V11 em andamento — espere terminar e repita o gate (j)' >&2; exit 1 ;;
  esac
  unset INFLIGHT
  ```

  A checagem não é atômica (TOCTOU): um writer ou sessão de operador pode conectar entre este assert e as consultas de schema/canário abaixo — a lista vazia reflete o snapshot desta consulta; reconfirme-a imediatamente antes do canário.

  Schema **asserido** (nomes exatos das migrations V9/V10/V11, todas obrigatórias no artefato de promoção `BACKEND_COMMIT` — se alguma faltar, o gate (j) já terá falhado). As consultas imprimem a saída observada como evidência e, em seguida, cada linha esperada é conferida com igualdade exata (`grep -qxF`); qualquer linha ausente incrementa o contador e o bloco termina com `exit 1`. Linhas **extras** nas consultas (PKs, `*_token_hash_key`, FKs para `users`) são esperadas e não são divergência:

  ```bash
  : "${PGUSER:?defina no gate (e)}"
  SCHEMA_MISSING=0
  check_schema() {  # $1=título, $2=saída observada, $3=linhas exatas esperadas
    local titulo="$1" saida="$2" esperadas="$3" linha
    while IFS= read -r linha; do
      [ -n "$linha" ] || continue
      if ! grep -qxF -- "$linha" <<<"$saida"; then
        echo "erro: schema sem linha esperada '$linha' ($titulo)" >&2
        SCHEMA_MISSING=$((SCHEMA_MISSING + 1))
      fi
    done <<<"$esperadas"
  }
  Q1="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT column_name, is_nullable, data_type FROM information_schema.columns WHERE table_name='access_tokens' AND column_name='device_id';")" \
    || { echo 'erro: consulta Q1 (device_id) falhou' >&2; exit 1; }
  printf 'Q1:\n%s\n' "$Q1"
  check_schema 'access_tokens.device_id' "$Q1" 'device_id|NO|uuid'
  Q2="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='access_tokens'::regclass AND contype='f';")" \
    || { echo 'erro: consulta Q2 (FKs de access_tokens) falhou' >&2; exit 1; }
  printf 'Q2:\n%s\n' "$Q2"
  check_schema 'FKs de access_tokens' "$Q2" 'access_tokens_device_id_fkey|FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE
access_tokens_user_id_fkey|FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE'
  Q3="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT conname FROM pg_constraint WHERE conrelid IN ('devices'::regclass,'dpop_proof_jtis'::regclass) ORDER BY conname;")" \
    || { echo 'erro: consulta Q3 (constraints) falhou' >&2; exit 1; }
  printf 'Q3:\n%s\n' "$Q3"
  check_schema 'constraints de devices/dpop_proof_jtis' "$Q3" 'devices_jkt_length
devices_pkey
devices_user_id_fkey
devices_user_jkt_unique
dpop_proof_jtis_pkey'
  Q4="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT indexname FROM pg_indexes WHERE tablename IN ('devices','dpop_proof_jtis','access_tokens') ORDER BY indexname;")" \
    || { echo 'erro: consulta Q4 (índices) falhou' >&2; exit 1; }
  printf 'Q4:\n%s\n' "$Q4"
  check_schema 'índices de devices/dpop_proof_jtis/access_tokens' "$Q4" 'access_tokens_pkey
access_tokens_token_hash_key
devices_last_seen_at_idx
devices_pkey
devices_user_jkt_unique
dpop_proof_jtis_expires_at_idx
dpop_proof_jtis_pkey
idx_access_tokens_device_id
idx_access_tokens_last_requested_at
idx_access_tokens_user_id'
  Q5="$(k3s kubectl -n simplimei exec statefulset/postgres -- psql -X -q -tA -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es -c \
    "SELECT column_name, data_type FROM information_schema.columns WHERE table_name='bank_accounts' AND column_name IN ('current_balance','initial_balance') ORDER BY column_name;")" \
    || { echo 'erro: consulta Q5 (saldos) falhou' >&2; exit 1; }
  printf 'Q5:\n%s\n' "$Q5"
  check_schema 'saldos de bank_accounts' "$Q5" 'current_balance|numeric
initial_balance|numeric'
  [ "$SCHEMA_MISSING" -eq 0 ] || { echo "erro: schema divergente — $SCHEMA_MISSING linha(s) esperada(s) ausente(s)" >&2; exit 1; }

  unset -f check_schema 2>/dev/null || true
  unset SCHEMA_MISSING Q1 Q2 Q3 Q4 Q5 2>/dev/null || true
  ```

  Ausência de uma linha esperada = schema fora do esperado: pare e siga §Política de falha (forward-only).

- [ ] **(k) Canário pré-V10 rejeitado + novo login DPoP funcionando.** Reapresente o token capturado em (d2) com o **esquema DPoP** e uma prova vinculada ao token (`ath`), e exija a rejeição no **lookup do token** — não apenas um 401. Um `Authorization: Bearer` retorna 401 no gate de esquema (`missing DPoP authorization`) sem nunca consultar o token, o que seria um falso positivo.

  ```bash
  : "${PRE_V10_TOKEN:?capture o token em (d2)}"
  : "${CANARY_KEY_DIR:?diretório da chave canário definido em (d2)}"
  : "${CANARY_JKT:?jkt da chave canário registrado em (d2)}"
  [ -f "$DPOP_KEY_FILE" ] || { echo "chave canária ausente em (k): $DPOP_KEY_FILE" >&2; exit 1; }
  CANARY_ID="canary-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  # Assine nova prova com ath = base64url(sha256(token)); o token vai por stdin (sem argv/log).
  PROOF_CANARY="$(printf '%s' "$PRE_V10_TOKEN" | node scripts/dpop-proof-raw.mjs GET "https://<HOST>/api/<rota-protegida>" --token-stdin)"
  ACTUAL_JKT="$(canary_jkt)"
  [ "$ACTUAL_JKT" = "$CANARY_JKT" ] || { echo "jkt da chave em (k) difere do registrado em (d2)" >&2; exit 1; }
  # Cabeçalhos em config curl (subshell umask 077) dentro do diretório canário: sem segredos em argv.
  (umask 077; printf 'header = "Authorization: DPoP %s"\nheader = "DPoP: %s"\nheader = "X-Correlation-ID: %s"\n' \
    "$PRE_V10_TOKEN" "$PROOF_CANARY" "$CANARY_ID" > "$CANARY_KEY_DIR/curl.conf")
  CANARY_CODE="$(curl -sS -o /dev/null -w '%{http_code}' --cacert '<root-ca>' \
    --config "$CANARY_KEY_DIR/curl.conf" \
    "https://<HOST>/api/<rota-protegida>")"
  [ "$CANARY_CODE" = '401' ] || { echo "canário deveria retornar 401, retornou $CANARY_CODE" >&2; exit 1; }
  # O 401 tem de vir do lookup do token (V10 apagou), não do esquema/prova.
  # Correlacione por X-Correlation-ID (o backend o propaga ao traceId), como em
  # scripts/dpop-smoke.sh:117-122.
  CANARY_LOGS=""
  for _ in 1 2 3 4 5; do
    CANARY_LOGS="$(k3s kubectl -n simplimei logs deploy/backend --since=10m 2>/dev/null | grep -F "$CANARY_ID" || true)"
    [ -n "$CANARY_LOGS" ] && break
    sleep 1
  done
  printf '%s\n' "$CANARY_LOGS" | grep -F 'Request rejected: invalid access token' >/dev/null \
    || { echo "nenhuma linha com $CANARY_ID e 'invalid access token': 401 pode ser de esquema/prova (falso positivo)" >&2; exit 1; }
  if printf '%s\n' "$CANARY_LOGS" | grep -F 'Request rejected: DPoP proof' >/dev/null; then
    echo "linha de $CANARY_ID contém 'Request rejected: DPoP proof': a prova foi rejeitada, não o token" >&2
    exit 1
  fi
  # Limpeza do material canário (chave efêmera e token em memória):
  rm -rf "$CANARY_KEY_DIR"
  unset PRE_V10_TOKEN DPOP_KEY_FILE CANARY_KEY_DIR CANARY_JKT PROOF_LOGIN PROOF_CANARY CANARY_LOGS
  ```

  O motivo esperado vem de `AccessTokenService.authenticate` → `InvalidAccessTokenException` (a V10 apaga os tokens, então o hash não existe e o lookup falha; a prova só precisa ser válida — `htu`/`htm`/`iat`/`ath` — para chegar ao lookup). A linha de log precisa conter o `X-Correlation-ID` **e** `Request rejected: invalid access token`; qualquer linha do mesmo ID com `Request rejected: DPoP proof` invalida o gate (a prova foi rejeitada, não o token).

  Em seguida, rode §DPoP (I21) → §Produção (após #55/#56) com `SMOKE_ENV=prod` (login-only) e exija `ssl_verify_result=0` e login/rota protegida passando. A prova primária do logout global é o token pré-V10 rejeitado. **Fallback de evidência:** se a linha de log de (k) se perder (janela `--since`/rotação de pod) e (k) tiver rodado uma única vez, **antes de qualquer novo login** `SELECT count(*) FROM access_tokens = 0` ainda é evidência válida do logout global — a proibição só vale **após** o primeiro login novo repovoar a tabela; a linha da V10 em (j) mais as linhas `Request rejected: invalid access token` do canário são evidência de suporte. Como token e chave são de uso único, prefira adiar a limpeza (`rm -rf`/`unset` no fim do bloco (k)) até o rollout ser aceito, se precisar conservar a evidência. Sem tokens, provas ou senhas na evidência.

- [ ] **(l) Aplicar a política de falha (forward-only).** Ver §Política de falha (forward-only).

### Política de falha (forward-only)

> **Somente para frente (forward-only).** Depois que a V9, V10 ou V11 é aplicada, esta release não tem rollback de imagem. Reverter apenas a imagem do backend — tag/digest anterior ou `kubectl rollout undo` — é proibido: o Flyway roda `validate-on-migrate` (default) e **falha** porque a imagem antiga não conhece as migrações aplicadas (a V10 também torna `access_tokens.device_id` NOT NULL, quebrando o login do código anterior). A única recuperação suportada é corrigir para frente com um novo deploy. Restaurar o backup reverte **schema e histórico Flyway** ao estado do dump, mas **descarta todos os dados posteriores** e **não é um caminho de rollback suportado**; use somente quando não houver correção para frente viável e com a perda de dados explicitamente aceita.

| Estado observado | Ação permitida |
|---|---|
| Nenhuma migração nova aplicada (nem V9) | Pode voltar a `LAST_KNOWN_GOOD`; ver §Incidentes. |
| `deploy.sh prod` com timeout/erro, estado de V9/V10/V11 incerto | Não reexecutar, não `rollout undo`; antes de classificar, exija a consulta de migração em andamento do gate (j) vazia e inspecione `flyway_schema_history` (gate j). |
| V9/V10 `success=true` (banco na V10) | Forward-only: novo deploy com correção (novo digest e/ou migração futura). Rollback de imagem só com o banco consistente com o conjunto de migrações da imagem antiga (restore). |
| V11 `success=true` (banco na V11, saldos `NUMERIC`) | Forward-only como acima: a imagem anterior não conhece a conversão para `NUMERIC` e o Flyway valida; rollback de imagem exige restauração coerente. |
| V11 falhou (ex.: conversão para `NUMERIC`) | Corrigir a causa e seguir para frente; não editar `flyway_schema_history` nem aplicar DDL manual sem revisão. |
| V9/V10 falhou / estado inconsistente | Corrigir a causa e seguir para frente; não editar `flyway_schema_history` nem aplicar DDL manual sem revisão. |
| Sem correção para frente viável | Restore completo do dump `pre-dpop-v10-*` (§Backup / Restore, passos 5–8), em janela de manutenção, aceitando a perda dos dados posteriores. Pré-requisitos: backend em 0 (passo 5), pods removidos (passo 6) e lock livre; **não** use `--allow-live-backend` aqui. |

Backup é recuperação de desastre, não rollback: o restore reverte schema e histórico Flyway, mas descarta os dados posteriores ao dump e não é caminho suportado. Registre todos os gates e evidências sanitizadas em #56; feche #73 somente após o smoke de produção.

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
  psql -U '<USUARIO>' -d projeto_es -c '\password <USUARIO>'
```
2. Aplique o Secret de forma idempotente (sem delete/recreate):

```bash
k3s kubectl -n simplimei create secret generic simplimei-backend \
  --from-env-file='<arquivo.env-atualizado>' \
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

6. Smoke-test de **outra máquina da rede que não a VM do cluster** (outro segmento/notebook da LAN), com `H=simplimei.lan` e a root exportada no passo 5 — resolução, porta, cadeia e validade. Definição de "de fora da rede" neste ambiente: outra máquina do segmento que roteia até a VM (não a VM, não de dentro do cluster); hotspot/4G só se aplicarem quando houver exposição pública — hoje não há. `simplimei.lan` não é DNS público — aponte a entrada no cliente de teste (`/etc/hosts` com o IP da VM, ou o DNS interno da rede); sem isso o passo 1 falha e não é problema de TLS. Transporte da root da VM para o cliente: `scp '<usuario>@<IP-VM>:~/simplimei-root-ca.crt' .`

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
  Instalação do k3d em `~/.local/bin` por download do binário da release, com
  `sha256` pinado por arquitetura e verificado **antes** de instalar (não use o
  `install.sh` de `main`):

  ```bash
  K3D_VERSION="v5.9.0"
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64|Linux/amd64) K3D_ASSET=k3d-linux-amd64; K3D_SHA256=06d8f25bc3a971c4eb29e0ff08429b180402db0f4dec838c9eac427e296800a0 ;;
    Linux/aarch64|Linux/arm64) K3D_ASSET=k3d-linux-arm64; K3D_SHA256=03cde5cf23e6e8e67de5a039ecf26e5b85aca82fba3e5d13dadf904cd218a250 ;;
    Darwin/x86_64|Darwin/amd64) K3D_ASSET=k3d-darwin-amd64; K3D_SHA256=b4aabc37534f95b9c764e7823f2df923f50d57600837aa60a06266cce47db732 ;;
    Darwin/arm64) K3D_ASSET=k3d-darwin-arm64; K3D_SHA256=fe106541d5d0a3f18debcd4d432a16f8c0ce3e6ddc06f8fbb6f696a122313e00 ;;
    *) echo "erro: SO/arquitetura não suportados para k3d: $(uname -s)/$(uname -m)" >&2; exit 1 ;;
  esac
  mkdir -p "$HOME/.local/bin" || exit 1
  K3D_TMP="$(mktemp)" || exit 1
  curl -fsSL --proto '=https' -o "$K3D_TMP" \
    "https://github.com/k3d-io/k3d/releases/download/${K3D_VERSION}/${K3D_ASSET}" \
    || { rm -f "$K3D_TMP"; echo 'erro: download do k3d falhou' >&2; exit 1; }
  [ -s "$K3D_TMP" ] || { rm -f "$K3D_TMP"; echo 'erro: download do k3d vazio' >&2; exit 1; }
  case "$K3D_SHA256" in
    ''|*[!0-9a-f]*) rm -f "$K3D_TMP"; echo 'erro: hash do k3d não é hexadecimal' >&2; exit 1 ;;
  esac
  [ "${#K3D_SHA256}" -eq 64 ] || { rm -f "$K3D_TMP"; echo 'erro: hash do k3d não tem 64 hex' >&2; exit 1; }
  if command -v sha256sum >/dev/null 2>&1; then
    K3D_RAW="$(sha256sum -- "$K3D_TMP")" || { rm -f "$K3D_TMP"; echo 'erro: sha256sum do k3d falhou' >&2; exit 1; }
  elif command -v shasum >/dev/null 2>&1; then
    K3D_RAW="$(shasum -a 256 "$K3D_TMP")" || { rm -f "$K3D_TMP"; echo 'erro: shasum do k3d falhou' >&2; exit 1; }
  else
    rm -f "$K3D_TMP"; echo 'erro: nem sha256sum nem shasum disponíveis' >&2; exit 1
  fi
  K3D_HASH="${K3D_RAW%% *}"
  [ "$K3D_HASH" = "$K3D_SHA256" ] || { rm -f "$K3D_TMP"; echo "erro: sha256 do k3d não confere ($K3D_HASH != $K3D_SHA256)" >&2; exit 1; }
  install -m 0755 "$K3D_TMP" "$HOME/.local/bin/k3d" || { rm -f "$K3D_TMP"; echo 'erro: instalação do k3d falhou' >&2; exit 1; }
  rm -f "$K3D_TMP"
  export PATH="$HOME/.local/bin:$PATH"
  k3d version || exit 1
  ```
- Checkout limpo do backend em `origin/dev` (o checkout de trabalho pode estar
  em outra branch sem DPoP). Registre o SHA testado.
- CA do ambiente para `--cacert`. **Nunca** use `curl -k` como evidência.
- Acesso aos logs do backend para correlacionar o motivo de cada 401.

### Laboratório descartável (k3d)

Defina os caminhos absolutos dos checkouts e execute os blocos deste
laboratório no mesmo shell: eles reutilizam `BACKEND_REPO`, `INFRA_DIR`,
`TLS_DIR`, `TLS_HOST`, `NODE_IP` e `PF`. O primeiro bloco ativa
`set -euo pipefail`: qualquer comando que falhar aborta o shell
(fail-fast) — não prossiga com variáveis vazias/stale e recomece do
primeiro bloco aplicável. Ajuste os valores antes de começar:

```bash
set -euo pipefail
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
CRICTL_VERSION="v1.37.0"
case "$(uname -m)" in
  x86_64) CRICTL_ARCH=amd64; CRICTL_SHA256=67c983ee8a6bbce73d39a186e633c5fe4f8a70e62171ac3bd92a9c1b2c601670 ;;
  aarch64|arm64) CRICTL_ARCH=arm64; CRICTL_SHA256=c9dfdf9ebc353a0027c88622206a5e90ee6f0e78cfabf1a9ef4dc575298fd555 ;;
  *) echo "erro: arquitetura não suportada para crictl: $(uname -m)" >&2; exit 1 ;;
esac
CRICTL_TGZ="/tmp/crictl.tgz"
curl -fsSLo "$CRICTL_TGZ" "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${CRICTL_ARCH}.tar.gz" || exit 1
[ -s "$CRICTL_TGZ" ] || { echo 'erro: download do crictl vazio' >&2; exit 1; }
# O hash esperado precisa ser 64 hex; aborta antes de confiar no sha256sum -c.
case "$CRICTL_SHA256" in
  ''|*[!0-9a-f]*) echo 'erro: hash esperado não é hexadecimal' >&2; exit 1 ;;
esac
[ "${#CRICTL_SHA256}" -eq 64 ] || { echo 'erro: hash esperado não tem 64 hex' >&2; exit 1; }
printf '%s  %s\n' "$CRICTL_SHA256" "$CRICTL_TGZ" | sha256sum -c - || { echo 'erro: sha256 do crictl não confere' >&2; exit 1; }
tar -xzf "$CRICTL_TGZ" -C /tmp crictl
docker cp /tmp/crictl k3d-dpop-lab-server-0:/tmp/crictl
NODE_IMAGE_ID="$(docker exec k3d-dpop-lab-server-0 /tmp/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock inspecti -o json backend-ci-local:73 | jq -r '.status.id')"
POD_IMAGE_ID="$(kubectl -n simplimei get pod -l app=backend -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' | sed 's/^.*@//')"
printf 'node=%s pod=%s\n' "$NODE_IMAGE_ID" "$POD_IMAGE_ID"
[ "$NODE_IMAGE_ID" = "$POD_IMAGE_ID" ]
```

Os hashes acima são os `sha256` oficiais da release `v1.37.0` (`.sha256` por arquitetura, verificados na implementação): o binário é validado **antes** de extrair/copiar, então um download adulterado falha em `sha256sum -c` e nunca chega ao `tar`/`docker cp`. Ao subir a versão do `crictl`, atualize `CRICTL_VERSION`, a URL e os dois hashes juntos.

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
sudo scripts/restore-postgres.sh '/var/backups/simplimei-postgres/backup-projeto_es-<DATA>.sql'
```

8. Restore (`--yes` executa; faz pre-backup salvo `--no-pre-backup`; recusa com backend vivo salvo `--allow-live-backend`):

```bash
sudo scripts/restore-postgres.sh '/var/backups/simplimei-postgres/backup-projeto_es-<DATA>.sql' --yes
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
sudo ALERT_WEBHOOK_URL='<sua-url-real>' provision/observability.sh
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

- Backend fora do ar: pods → logs → `rollout restart`; se persistir, volte à imagem anterior com `k3s kubectl -n simplimei rollout undo deployment/backend` **somente se nenhuma migração nova foi aplicada (nem V9, nem V10, nem V11)** (ver §Rollout forward-only DPoP (V9/V10/V11)). Depois de V9/V10/V11 aplicada, rollback de imagem é inválido: o Flyway `validate-on-migrate` falha porque a imagem antiga não conhece as migrações aplicadas; para voltar à imagem anterior é preciso restaurar o banco a um estado consistente com o conjunto de migrações daquela imagem (§Backup / Restore) — siga a política forward-only.
- Postgres: rotação de credenciais (§Banco de dados) e dump/restore (§Backup / Restore).
