#!/usr/bin/env bash
# Smoke DPoP fim a fim pelo Ingress Traefik (issue #73).
#
# Prova que o `htu` assinado pelo cliente coincide com a URL reconstruída pelo
# backend atrás do Ingress, e que cabeçalhos encaminhados pelo cliente não
# substituem os valores do proxy. As provas são geradas pelo script oficial do
# backend (`scripts/dpop-proof.mjs`); o helper local só assina `htu` literal
# com porta default explícita (`:443`), que o WHATWG URL remove.
#
# Requisitos: bash, curl, jq, node >= 18, sha256sum ou shasum, acesso ao backend (logs) e à CA usada
# pelo Ingress. Nunca use `-k`. Nenhum token/prova/senha é impresso.
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RAW_PROOF_SCRIPT="$ROOT/scripts/dpop-proof-raw.mjs"
NODE_BIN="${NODE_BIN:-node}"

usage() {
  cat >&2 <<'EOF'
uso: SMOKE_ENV=lab|prod BASE_URL=https://host CA_CERT=ca.crt \
       SMOKE_DIRECT_URL=http://127.0.0.1:18080 SMOKE_LOG_CMD='kubectl ...' \
       [BACKEND_DIR=/caminho/backend | DPOP_PROOF_SCRIPT=/caminho/dpop-proof.mjs] \
       [SMOKE_REGISTER=1] [SMOKE_IDENTIFIER=... SMOKE_PASSWORD=...] \
       [RESOLVE=host:443:ip] [SMOKE_ALLOW_NO_LOG_CHECK=1] \
       ./scripts/dpop-smoke.sh
EOF
  exit 2
}

die() { printf '[smoke] erro: %s\n' "$*" >&2; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || die "comando não encontrado: $1"; }
sha256_of() {
  local raw
  if command -v sha256sum >/dev/null 2>&1; then
    raw="$(sha256sum -- "$1")" || die "falha ao calcular sha256 de: $1"
  elif command -v shasum >/dev/null 2>&1; then
    raw="$(shasum -a 256 "$1")" || die "falha ao calcular sha256 de: $1"
  else
    die "comando não encontrado: sha256sum nem shasum (instale um dos dois)"
  fi
  printf '%s\n' "${raw%% *}"
}

SMOKE_ENV="${SMOKE_ENV:-}"
BASE_URL="${BASE_URL:-}"
CA_CERT="${CA_CERT:-}"
RESOLVE="${RESOLVE:-}"
SMOKE_REGISTER="${SMOKE_REGISTER:-0}"
SMOKE_IDENTIFIER="${SMOKE_IDENTIFIER:-}"
SMOKE_PASSWORD="${SMOKE_PASSWORD:-}"
SMOKE_DIRECT_URL="${SMOKE_DIRECT_URL:-}"
SMOKE_LOG_CMD="${SMOKE_LOG_CMD:-}"
SMOKE_ALLOW_NO_LOG_CHECK="${SMOKE_ALLOW_NO_LOG_CHECK:-0}"

[ -n "$SMOKE_ENV" ] || usage
case "$SMOKE_ENV" in lab|prod) ;; *) die "SMOKE_ENV deve ser lab ou prod" ;; esac
[ -n "$BASE_URL" ] || usage
[[ "$BASE_URL" == https://* ]] || die "BASE_URL deve ser https://..."
[ -n "$CA_CERT" ] || die "CA_CERT é obrigatório (sem -k)"
[ -r "$CA_CERT" ] || die "CA_CERT não encontrado: $CA_CERT"

if [ -z "${DPOP_PROOF_SCRIPT:-}" ]; then
  [ -n "${BACKEND_DIR:-}" ] || die "defina BACKEND_DIR (repo backend) ou DPOP_PROOF_SCRIPT"
  DPOP_PROOF_SCRIPT="$BACKEND_DIR/scripts/dpop-proof.mjs"
fi
[ -r "$DPOP_PROOF_SCRIPT" ] || die "dpop-proof.mjs não encontrado: $DPOP_PROOF_SCRIPT"
[ -r "$RAW_PROOF_SCRIPT" ] || die "helper não encontrado: $RAW_PROOF_SCRIPT"
[ -n "$SMOKE_DIRECT_URL" ] || die "SMOKE_DIRECT_URL é obrigatório (port-forward do backend para os casos 17-20)"
[ -n "$SMOKE_LOG_CMD" ] || [ "$SMOKE_ALLOW_NO_LOG_CHECK" = "1" ] || \
  die "SMOKE_LOG_CMD é obrigatório para correlacionar o motivo de cada 401 (ou SMOKE_ALLOW_NO_LOG_CHECK=1 apenas para depuração)"

need curl
need jq
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || \
  die "comando não encontrado: sha256sum nem shasum (instale um dos dois)"
if [ "$NODE_BIN" = "node" ]; then need node; fi
if [ "$SMOKE_REGISTER" = "1" ]; then need openssl; need od; fi

BASE_URL="${BASE_URL%/}"
[[ "$BASE_URL" != *'?'* && "$BASE_URL" != *'#'* ]] || die "BASE_URL deve ser apenas a origem, sem query/fragment"
PUBLIC_AUTHORITY="${BASE_URL#https://}"
case "$PUBLIC_AUTHORITY" in */*) die "BASE_URL deve ser apenas a origem (sem path)" ;; esac
case "$PUBLIC_AUTHORITY" in *:*) die "BASE_URL deve ser apenas a origem, sem porta explícita" ;; esac
PUBLIC_HOST="$PUBLIC_AUTHORITY"
PUBLIC_ORIGIN="https://$PUBLIC_HOST"

if [ "$SMOKE_ENV" = "prod" ] && [ "$SMOKE_REGISTER" = "1" ]; then
  die "SMOKE_REGISTER=1 é proibido em produção"
fi
if [ "$SMOKE_REGISTER" = "1" ]; then
  [ "$SMOKE_ENV" = "lab" ] || die "registro só é permitido no laboratório"
else
  [ -n "$SMOKE_IDENTIFIER" ] && [ -n "$SMOKE_PASSWORD" ] || \
    die "modo login-only exige SMOKE_IDENTIFIER e SMOKE_PASSWORD"
fi

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/dpop-smoke.XXXXXX")"
export DPOP_KEY_FILE="$WORKDIR/dpop-key.json"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

CURL=(curl -sS --http1.1 --noproxy '*' --cacert "$CA_CERT" \
      -o "$WORKDIR/body" -D "$WORKDIR/headers" -w '%{http_code}')
if [ -n "$RESOLVE" ]; then CURL+=(--resolve "$RESOLVE"); fi

PASSED=0
FAILED=0
FAILURES=()

record_pass() {
  PASSED=$((PASSED + 1))
  printf 'PASS case=%-3s %-44s status=%s expected=%s dpop_header=%s reason=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "${6:-}"
}
record_fail() {
  FAILED=$((FAILED + 1))
  FAILURES+=("$1")
  printf 'FAIL case=%-3s %-44s status=%s expected=%s dpop_header=%s reason=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "${6:-}" >&2
}
record_info() {
  printf 'INFO case=%-3s %-44s status=%s (diagnóstico, não-gate) reason=%s\n' \
    "$1" "$2" "$3" "${4:-}"
}

has_dpop_header() { grep -qi '^www-authenticate:[[:space:]]*DPoP algs="ES256"' "$WORKDIR/headers"; }

log_count_corr() {
  # Conta o motivo apenas nas linhas do caso atual (X-Correlation-ID único por
  # caso, propagado pelo backend para o traceId em todas as linhas de log).
  [ -n "$SMOKE_LOG_CMD" ] || { printf '0'; return; }
  bash -c "$SMOKE_LOG_CMD" 2>/dev/null | grep -F "$1" | grep -F -c "Request rejected: DPoP proof $2" || true
}

wait_log_corr() {
  local corr="$1" reason="$2" now
  for _ in 1 2 3 4 5; do
    now="$(log_count_corr "$corr" "$reason")"
    if [ "${now:-0}" -gt 0 ]; then return 0; fi
    sleep 1
  done
  return 1
}

make_proof() {
  local method="$1" url="$2" token="${3:-}"
  if [ -n "$token" ]; then
    printf '%s' "$token" | "$NODE_BIN" "$RAW_PROOF_SCRIPT" "$method" "$url" --token-stdin
  else
    "$NODE_BIN" "$DPOP_PROOF_SCRIPT" "$method" "$url"
  fi
}

make_raw_proof() {
  local method="$1" url="$2" token="${3:-}"
  if [ -n "$token" ]; then
    printf '%s' "$token" | "$NODE_BIN" "$RAW_PROOF_SCRIPT" "$method" "$url" --token-stdin
  else
    "$NODE_BIN" "$RAW_PROOF_SCRIPT" "$method" "$url"
  fi
}

# Encode a value as a curl-config quoted string (JSON string syntax is compatible).
curl_config_value() {
  printf '%s\0' "$1" | "$NODE_BIN" -e '
    let value = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", chunk => value += chunk);
    process.stdin.on("end", () => process.stdout.write(JSON.stringify(value.slice(0, -1))));
  '
}

json_object() {
  printf '%s\0' "$@" | "$NODE_BIN" -e '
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
    process.stdin.on("end", () => {
      const [document, name, password, email] = values;
      process.stdout.write(JSON.stringify({ document, name, password, email }));
    });
  '
}

login_json() {
  printf '%s\0' "$@" | "$NODE_BIN" -e '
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
  '
}

# do_case <id> <nome> <status_esperado> <motivo_log|""> <metodo> <url> <body> <token> <proof> [curl args...]
do_case() {
  local id="$1" name="$2" expected="$3" expected_reason="$4"
  local method="$5" url="$6" data="$7" token="$8" proof="$9"
  shift 9
  local -a extra=("$@")
  # Identificador único por caso: o backend propaga X-Correlation-ID para o
  # traceId em todas as linhas de log, isolando o motivo de cada 401.
  local corr="smoke-${id}-$$-$(date +%s)-$RANDOM"
  local config="$WORKDIR/curl-config"
  { printf 'request = %s\n' "$(curl_config_value "$method")"
    printf 'header = %s\n' "$(curl_config_value 'Accept: application/json')"
    printf 'header = %s\n' "$(curl_config_value "X-Correlation-ID: $corr")"
    [ -n "$data" ] && { printf 'header = %s\n' "$(curl_config_value 'Content-Type: application/json')"; printf 'data = %s\n' "$(curl_config_value "$data")"; }
    [ -n "$proof" ] && printf 'header = %s\n' "$(curl_config_value "DPoP: $proof")"
    [ -n "$token" ] && printf 'header = %s\n' "$(curl_config_value "Authorization: DPoP $token")"
    while [ "$#" -gt 0 ]; do
      if [ "$1" = '-H' ] && [ "$#" -ge 2 ]; then printf 'header = %s\n' "$(curl_config_value "$2")"; shift 2
      else shift; fi
    done
  } > "$config"

  local status
  if ! status="$("${CURL[@]}" --config "$config" "$url")"; then status=000; fi

  local header=no
  if has_dpop_header; then header=yes; fi

  if [ "$status" != "$expected" ]; then
    record_fail "$id" "$name" "$status" "$expected" "$header" "$expected_reason"
    return 0
  fi
  if [ "$expected" = "401" ] && [ "$header" != "yes" ]; then
    record_fail "$id" "$name" "$status" "$expected" "$header" "$expected_reason"
    return 0
  fi
  if [ "$expected" = "404" ] && [ "$header" = "yes" ]; then
    record_fail "$id" "$name" "$status" "$expected" "$header" "404 com WWW-Authenticate DPoP"
    return 0
  fi
  if [ "$expected" = "404" ]; then
    # O Traefik responde 404 com corpo próprio; a app responde 404 sem esse
    # corpo. Verificação dentro do do_case para registrar exatamente um
    # resultado por caso.
    if grep -Fq '404 page not found' "$WORKDIR/body"; then
      record_fail "$id" "$name" "$status" "$expected" "$header" "404 do Traefik, nao da app"
      return 0
    fi
  fi
  if [ -n "$expected_reason" ] && [ "$SMOKE_ALLOW_NO_LOG_CHECK" != "1" ]; then
    if ! wait_log_corr "$corr" "$expected_reason"; then
      record_fail "$id" "$name" "$status" "$expected" "$header" "log:$expected_reason não observado"
      return 0
    fi
  fi
  record_pass "$id" "$name" "$status" "$expected" "$header" "$expected_reason"
}

# do_diagnostic <id> <nome> <metodo> <url> <token> <proof> [curl args...]
do_diagnostic() {
  local id="$1" name="$2" method="$3" url="$4" token="$5" proof="$6"
  shift 6
  local -a extra=("$@")
  local config="$WORKDIR/curl-config"
  { printf 'request = %s\n' "$(curl_config_value "$method")"
    printf 'header = %s\n' "$(curl_config_value 'Accept: application/json')"
    [ -n "$proof" ] && printf 'header = %s\n' "$(curl_config_value "DPoP: $proof")"
    [ -n "$token" ] && printf 'header = %s\n' "$(curl_config_value "Authorization: DPoP $token")"
    while [ "$#" -gt 0 ]; do
      if [ "$1" = '-H' ] && [ "$#" -ge 2 ]; then printf 'header = %s\n' "$(curl_config_value "$2")"; shift 2
      else shift; fi
    done
  } > "$config"
  local status
  if ! status="$("${CURL[@]}" --config "$config" "$url")"; then status=000; fi
  local header=no
  if has_dpop_header; then header=yes; fi
  local reason="status observado; header=$header"
  record_info "$id" "$name" "$status" "$reason"
  DIAG_OBSERVED+=("$id:$status")
}
DIAG_OBSERVED=()

printf '[smoke] env=%s base=%s direct=%s\n' "$SMOKE_ENV" "$PUBLIC_ORIGIN" "$SMOKE_DIRECT_URL"
PROOF_SCRIPT_SHA256="$(sha256_of "$DPOP_PROOF_SCRIPT")" || die "falha ao calcular sha256 de $DPOP_PROOF_SCRIPT"
RAW_HELPER_SHA256="$(sha256_of "$RAW_PROOF_SCRIPT")" || die "falha ao calcular sha256 de $RAW_PROOF_SCRIPT"
printf '[smoke] proof_script_sha256=%s raw_helper_sha256=%s\n' \
  "$PROOF_SCRIPT_SHA256" "$RAW_HELPER_SHA256"

# 0 — preflight TLS/ingress.
do_case 0 "health pelo ingress" 200 "" GET "$PUBLIC_ORIGIN/api/health" "" "" ""

# 1/2 — registro (lab) e login.
REGISTER_BODY=""
if [ "$SMOKE_REGISTER" = "1" ]; then
  RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
  DOCUMENT="$(date -u +%s)$(( $(od -An -N2 -tu2 /dev/urandom) % 10 ))"
  EMAIL="smoke-${RUN_ID}@example.com"
  PASSWORD="${SMOKE_PASSWORD:-smoke-$(openssl rand -hex 16)}"
  IDENTIFIER="$EMAIL"
  REGISTER_BODY="$(json_object "$DOCUMENT" 'DPoP Smoke' "$PASSWORD" "$EMAIL")"
  PROOF_REGISTER="$(make_proof POST "$PUBLIC_ORIGIN/api/auth/register")"
  do_case 1 "registro (lab)" 201 "" POST "$PUBLIC_ORIGIN/api/auth/register" \
    "$REGISTER_BODY" "" "$PROOF_REGISTER"
else
  printf 'SKIP case=01 %-44s (SMOKE_REGISTER=0; login-only)\n' "registro (lab)"
  IDENTIFIER="$SMOKE_IDENTIFIER"
  PASSWORD="$SMOKE_PASSWORD"
fi

LOGIN_BODY="$(login_json "$IDENTIFIER" "$PASSWORD")"
PROOF_LOGIN="$(make_proof POST "$PUBLIC_ORIGIN/api/auth/login")"
do_case 2 "login" 200 "" POST "$PUBLIC_ORIGIN/api/auth/login" \
  "$LOGIN_BODY" "" "$PROOF_LOGIN"
TOKEN_MAIN="$(jq -er '.token' "$WORKDIR/body")" || die "login sem token"

# Segundo login: token independente para o caso de ath de outro token.
PROOF_LOGIN_ALT="$(make_proof POST "$PUBLIC_ORIGIN/api/auth/login")"
do_case 2b "login alternativo (setup)" 200 "" POST "$PUBLIC_ORIGIN/api/auth/login" \
  "$LOGIN_BODY" "" "$PROOF_LOGIN_ALT"
TOKEN_ALT="$(jq -er '.token' "$WORKDIR/body")" || die "login alternativo sem token"
[ "$TOKEN_MAIN" != "$TOKEN_ALT" ] || die "tokens de login deveriam ser distintos"

# 3 — rota protegida; id do usuário para o caso de query.
PROOF_ME="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 3 "rota protegida" 200 "" GET "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_ME"
USER_ID="$(jq -er '.id' "$WORKDIR/body")" || die "GET /api/auth/me não retornou id"

# 4 — prova de URL interna recusada.
PROOF_INTERNAL="$(make_proof GET 'http://backend.simplimei.svc.cluster.local:8080/api/auth/me' "$TOKEN_MAIN")"
do_case 4 "prova de URL interna recusada" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_INTERNAL"

# 5/5b — spoof de X-Forwarded-* e Forwarded com prova forjada.
PROOF_EVIL="$(make_proof GET 'http://evil.example:8080/api/auth/me' "$TOKEN_MAIN")"
do_case 5 "spoof X-Forwarded-* + prova forjada" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_EVIL" \
  -H "X-Forwarded-Proto: http" -H "X-Forwarded-Host: evil.example" -H "X-Forwarded-Port: 8080"
PROOF_EVIL_FORWARDED="$(make_proof GET 'http://evil.example:8080/api/auth/me' "$TOKEN_MAIN")"
do_case 5b "spoof Forwarded + prova forjada" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_EVIL_FORWARDED" \
  -H "Forwarded: host=evil.example;proto=http"

# 6/6b — headers forjados não alteram a prova pública.
PROOF_PUBLIC_SPOOF="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 6 "spoof X-Forwarded-* nao afeta prova publica" 200 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_PUBLIC_SPOOF" \
  -H "X-Forwarded-Proto: http" -H "X-Forwarded-Host: evil.example" -H "X-Forwarded-Port: 8080"
PROOF_PUBLIC_FORWARDED="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 6b "spoof Forwarded nao afeta prova publica" 200 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_PUBLIC_FORWARDED" \
  -H "Forwarded: host=evil.example;proto=http"

# 7/9/10/11 — porta e scheme cross-form.
PROOF_HTU_443="$(make_raw_proof GET "https://$PUBLIC_HOST:443/api/auth/me" "$TOKEN_MAIN")"
do_case 7 "htu :443 / request implicito" 200 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_HTU_443"
PROOF_IMPLICIT="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 8 "htu implicito / request Host :443" 200 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_IMPLICIT" \
  -H "Host: $PUBLIC_HOST:443"
PROOF_BOTH_443="$(make_raw_proof GET "https://$PUBLIC_HOST:443/api/auth/me" "$TOKEN_MAIN")"
do_case 9 "htu :443 / request Host :443" 200 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_BOTH_443" \
  -H "Host: $PUBLIC_HOST:443"
PROOF_8443="$(make_proof GET "https://$PUBLIC_HOST:8443/api/auth/me" "$TOKEN_MAIN")"
do_case 10 "porta nao-default recusada" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_8443"
PROOF_HTTP="$(make_proof GET "http://$PUBLIC_HOST/api/auth/me" "$TOKEN_MAIN")"
do_case 11 "scheme http recusado" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_HTTP"

# 12 — query string chega à aplicação (sem query o endpoint responde 400).
PROOF_QUERY="$(make_proof GET "$PUBLIC_ORIGIN/api/users/$USER_ID/categories" "$TOKEN_MAIN")"
do_case 12 "query string chega a aplicacao" 200 "" GET \
  "$PUBLIC_ORIGIN/api/users/$USER_ID/categories?context=PERSONAL" "" "$TOKEN_MAIN" "$PROOF_QUERY"

# 13/14 — trailing slash divergente/coincidente.
PROOF_SLASH_NO="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 13 "trailing slash divergente" 401 "htu mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me/" "" "$TOKEN_MAIN" "$PROOF_SLASH_NO"
PROOF_SLASH_YES="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me/" "$TOKEN_MAIN")"
do_case 14 "trailing slash coincidente (404 da app)" 404 "" GET \
  "$PUBLIC_ORIGIN/api/auth/me/" "" "$TOKEN_MAIN" "$PROOF_SLASH_YES"

# 15 — replay de prova aceita imediatamente antes (par adjacente: evita que
# o iat expire a janela max-age + clock-skew entre a emissão e o replay).
PROOF_REPLAY="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
{ printf 'request = %s\n' "$(curl_config_value GET)"
  printf 'header = %s\n' "$(curl_config_value 'Accept: application/json')"
  printf 'header = %s\n' "$(curl_config_value "DPoP: $PROOF_REPLAY")"
  printf 'header = %s\n' "$(curl_config_value "Authorization: DPoP $TOKEN_MAIN")"
} > "$WORKDIR/curl-config"
replay_setup_status=000
if replay_setup_status="$("${CURL[@]}" --config "$WORKDIR/curl-config" "$PUBLIC_ORIGIN/api/auth/me")"; then :; else replay_setup_status=000; fi
if [ "$replay_setup_status" != "200" ]; then
  record_fail 15 "replay da mesma prova" "$replay_setup_status" 200 yes "setup do replay nao aceito"
else
  do_case 15 "replay da mesma prova" 401 "replayed jti" GET \
    "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_REPLAY"
fi

# 16/16b — ath ausente e ath de outro token.
PROOF_NO_ATH="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me")"
do_case 16 "prova sem ath" 401 "ath mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_NO_ATH"
PROOF_ATH_OTHER="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 16b "ath de outro token" 401 "ath mismatch" GET \
  "$PUBLIC_ORIGIN/api/auth/me" "" "$TOKEN_ALT" "$PROOF_ATH_OTHER"

# 17/18 — reverso obrigatório: prova pública direto no backend deve falhar;
# prova da URL direta deve passar. Prova que o htu é reconstruído da requisição.
DIRECT_ORIGIN="${SMOKE_DIRECT_URL%/}"
DIRECT_ORIGIN="${DIRECT_ORIGIN%/api}"
PROOF_DIRECT_REVERSE="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 17 "reverso: prova publica direto no backend" 401 "htu mismatch" GET \
  "$DIRECT_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_DIRECT_REVERSE"
PROOF_DIRECT_OK="$(make_proof GET "$DIRECT_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_case 18 "controle direto com htu correto" 200 "" GET \
  "$DIRECT_ORIGIN/api/auth/me" "" "$TOKEN_MAIN" "$PROOF_DIRECT_OK"

# 19/20 — diagnóstico da causa raiz, não-gate. Spring `native` confia em
# 127.0.0.0/8, 10/8, 172.16/12, 192.168/16 e 169.254/16; um peer direto
# confiável pode forjar headers por design. O gate de spoof é o caminho Traefik.
PROOF_DIAG_PUBLIC="$(make_proof GET "$PUBLIC_ORIGIN/api/auth/me" "$TOKEN_MAIN")"
do_diagnostic 19 "diagnostico: spoof direto confiavel" GET \
  "$DIRECT_ORIGIN/api/auth/me" "$TOKEN_MAIN" "$PROOF_DIAG_PUBLIC" \
  -H "Host: $PUBLIC_HOST" -H "X-Forwarded-Host: $PUBLIC_HOST" \
  -H "X-Forwarded-Proto: https" -H "Forwarded: host=$PUBLIC_HOST;proto=https"
PROOF_DIAG_EVIL="$(make_proof GET 'http://evil.example/api/auth/me' "$TOKEN_MAIN")"
do_diagnostic 20 "diagnostico: prova forjada direto" GET \
  "$DIRECT_ORIGIN/api/auth/me" "$TOKEN_MAIN" "$PROOF_DIAG_EVIL" \
  -H "Host: $PUBLIC_HOST" -H "X-Forwarded-Host: $PUBLIC_HOST" \
  -H "X-Forwarded-Proto: https" -H "Forwarded: host=$PUBLIC_HOST;proto=https"

printf '\n[smoke] resultado: %d passed, %d failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
  printf '[smoke] falhas: %s\n' "${FAILURES[*]}" >&2
  exit 1
fi
