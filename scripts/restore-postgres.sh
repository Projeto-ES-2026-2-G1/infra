#!/usr/bin/env bash
# Restore lógico do PostgreSQL do projeto_es — issue #27 (.github).
# Uso: scripts/restore-postgres.sh DUMP_FILE [--yes] [--no-pre-backup] [--allow-live-backend]
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_SCRIPT="$ROOT/scripts/backup-postgres.sh"

log() { printf '[restore] %s\n' "$*"; }
die() { printf '[restore] erro: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Uso: ${0##*/} DUMP_FILE [--yes] [--no-pre-backup] [--allow-live-backend]

Restaura o banco projeto_es a partir de um dump SQL no StatefulSet postgres
(namespace simplimei). Sem --yes o script apenas exibe o plano (dry-run).

Opções:
  --yes              executa o restore (sem isso é dry-run)
  --no-pre-backup    não faz backup de segurança antes do restore
  --allow-live-backend
                     prossegue mesmo com réplicas do backend vivas (por padrão o
                     restore recusa: use janela de manutenção). NÃO contorna erro
                     de verificação do backend: falha de API/RBAC/rede aborta
                     sempre (fail-closed, sem retry). Pods Terminating contam
                     como vivos; espere-os sumirem antes do --yes.
  --help             exibe esta ajuda
EOF
}

DUMP_FILE=""
YES=false
NO_PRE=false
ALLOW_LIVE=false
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=true ;;
    --no-pre-backup) NO_PRE=true ;;
    --allow-live-backend) ALLOW_LIVE=true ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *)
      if [ -z "$DUMP_FILE" ]; then
        DUMP_FILE="$1"
      else
        usage >&2; exit 2
      fi
      ;;
  esac
  shift
done
while [ $# -gt 0 ]; do case "$1" in *) if [ -z "$DUMP_FILE" ]; then DUMP_FILE="$1"; else usage >&2; exit 2; fi ;; esac; shift; done

[ -n "$DUMP_FILE" ] || { usage >&2; exit 2; }

# --- kubectl / kubeconfig ----------------------------------------------------
if [ -z "${KUBECONFIG:-}" ] && [ -f /etc/rancher/k3s/k3s.yaml ]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null 2>&1; then
    KUBECTL="kubectl"
  elif command -v k3s >/dev/null 2>&1; then
    KUBECTL="k3s kubectl"
  else
    die "kubectl não encontrado (instale kubectl ou rode na VM com K3s)"
  fi
fi

command -v base64 >/dev/null 2>&1 || die "base64 é obrigatório (instale coreutils)"
command -v flock >/dev/null 2>&1 || die "flock é obrigatório (instale util-linux)"
command -v awk >/dev/null 2>&1 || die "awk é obrigatório (instale awk/gawk)"

# backend_live_count — ecoa no stdout a contagem "viva" do backend.
# 0 = deploy/backend ausente; 1 = não foi possível verificar (fail-closed, sem retry).
# "vivo" = spec.replicas > 0, ou status.replicas/readyReplicas > 0, ou pods do seletor.
# O seletor vem de .spec.selector.matchLabels; matchExpressions aborta explícito.
# Pods Terminating/pendentes contam como vivos (por isso o passo 6 do runbook é
# obrigatório antes do --yes). Falha de consulta (API/RBAC/rede/timeout) sempre
# retorna 1 — --allow-live-backend não contorna erro de verificação.
backend_live_count() {
  local out name spec replicas ready selector expressions pods val

  # 404 suprimido por --ignore-not-found; auth/RBAC/rede/timeout saem != 0.
  if ! out="$($KUBECTL -n simplimei get deploy/backend --ignore-not-found \
      -o 'go-template={{.metadata.name}}|{{.spec.replicas}}|{{.status.replicas}}|{{.status.readyReplicas}}|{{range $k,$v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}|{{range .spec.selector.matchExpressions}}x{{end}}')"; then
    printf '[restore] erro: falha ao consultar deploy/backend (ver stderr do kubectl)\n' >&2
    return 1
  fi
  [ -n "$out" ] || { printf '0\n'; return 0; }

  # '|' não é IFS-whitespace: preserva campos vazios (omitempty) no scale 0.
  # read guardado: errexit é suspenso quando a função roda em contexto de condição.
  IFS='|' read -r name spec replicas ready selector expressions <<< "$out" || {
    printf '[restore] erro: saída inesperada do kubectl para deploy/backend\n' >&2
    return 1
  }
  [ -n "$name" ] || { printf '[restore] erro: saída vazia/inesperada do kubectl para deploy/backend\n' >&2; return 1; }
  selector="${selector%,}"

  # go-template rende "<no value>" para campos ausentes; normaliza para "".
  # spec ausente = default 1 do apiserver; >0 fecha corrida de deploy recém-criado.
  [ "$spec" = "<no value>" ] && spec=""
  [ "$replicas" = "<no value>" ] && replicas=""
  [ "$ready" = "<no value>" ] && ready=""
  [ -n "$spec" ] || spec=1
  case "$spec" in
    *[!0-9]*) printf '[restore] erro: .spec.replicas inválido em deploy/backend: %s\n' "$spec" >&2; return 1 ;;
  esac
  if [ "$spec" -gt 0 ]; then printf '%s\n' "$spec"; return 0; fi

  for val in "$replicas" "$ready"; do
    case "$val" in
      ''|*[!0-9]*) ;;
      *) if [ "$val" -gt 0 ]; then printf '%s\n' "$val"; return 0; fi ;;
    esac
  done

  [ -z "$expressions" ] || {
    printf '[restore] erro: deploy/backend usa .spec.selector.matchExpressions; apenas matchLabels é suportado\n' >&2
    return 1
  }
  [ -n "$selector" ] || {
    printf '[restore] erro: deploy/backend sem .spec.selector.matchLabels\n' >&2
    return 1
  }

  if ! pods="$($KUBECTL -n simplimei get pods -l "$selector" -o name)"; then
    printf '[restore] erro: falha ao listar pods (seletor %s; ver stderr do kubectl)\n' "$selector" >&2
    return 1
  fi
  # -o name sem header; "No resources found" vai para stderr; exit != 0 já foi checado.
  printf '%s\n' "$pods" | awk '/^pod\// { n++ } END { print n + 0 }'
}

# --- preflight ---------------------------------------------------------------
[ -e "$DUMP_FILE" ] || die "arquivo de dump não encontrado: $DUMP_FILE"
[ -f "$DUMP_FILE" ] || die "caminho não é um arquivo regular: $DUMP_FILE"
[ -r "$DUMP_FILE" ] || die "arquivo de dump não legível: $DUMP_FILE"
[ -s "$DUMP_FILE" ] || die "arquivo de dump está vazio: $DUMP_FILE"
grep -q "^-- PostgreSQL database dump" "$DUMP_FILE" || die "arquivo não parece um dump do pg_dump (cabeçalho ausente): $DUMP_FILE"
tail -n 20 "$DUMP_FILE" | grep -q "^-- PostgreSQL database dump complete$" || die "dump incompleto (rodapé ausente — transferência truncada?): $DUMP_FILE"

if ! $KUBECTL version >/dev/null 2>&1; then
  die "kubectl não consegue falar com o cluster (verifique KUBECONFIG=${KUBECONFIG:-<não definido>} e o serviço K3s)"
fi

if ! $KUBECTL -n simplimei get secret simplimei-backend >/dev/null 2>&1; then
  die "secret 'simplimei-backend' não encontrado no namespace simplimei"
fi

if ! $KUBECTL -n simplimei get statefulset postgres >/dev/null 2>&1; then
  die "statefulset 'postgres' não encontrado no namespace simplimei"
fi

PGUSER="$($KUBECTL -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)" ||
  die "não foi possível ler POSTGRES_USER do secret simplimei-backend"
[ -n "$PGUSER" ] || die "POSTGRES_USER está vazio no secret simplimei-backend"

# --- dry-run -----------------------------------------------------------------
if ! $YES; then
  log "dry-run: nenhuma alteração será feita"
  if $NO_PRE; then
    log "dry-run: pre-backup seria ignorado (--no-pre-backup)"
  else
    if [ -x "$BACKUP_SCRIPT" ]; then
      log "dry-run: pre-backup: BACKUP_NO_LOCK=1 BACKUP_PREFIX=pre-restore-projeto_es $BACKUP_SCRIPT (sob o lock deste restore)"
    else
      die "dry-run: pre-backup recusado — script não encontrado ou não executável: $BACKUP_SCRIPT (crie-o a partir da issue #27 e torne-o executável: chmod +x)"
    fi
  fi
  log "dry-run: restore: cat \"$DUMP_FILE\" | $KUBECTL -n simplimei exec -i statefulset/postgres -- psql --single-transaction -v ON_ERROR_STOP=1 -U \"$PGUSER\" -d projeto_es"
  log "dry-run: pós-check: $KUBECTL -n simplimei exec statefulset/postgres -- psql -U \"$PGUSER\" -d projeto_es -c '\\dt'"
  verify_ok=1
  if ! LIVE_COUNT="$(backend_live_count)"; then
    log "aviso: não foi possível verificar o estado do backend; --yes abortará até a consulta voltar a funcionar"
    verify_ok=0
    LIVE_COUNT=0
  fi
  case "$LIVE_COUNT" in
    ''|*[!0-9]*) die "contagem inválida de backend (${LIVE_COUNT:-vazio}); abortando" ;;
  esac
  if [ "$verify_ok" -eq 1 ] && [ "$LIVE_COUNT" -gt 0 ]; then
    log "aviso: backend vivo ($LIVE_COUNT réplica(s)/pod(s)) — --yes exigirá --allow-live-backend ou scale --replicas=0"
  fi
  if [ "$verify_ok" -eq 1 ]; then
    log "ok: plano exibido (dry-run; use --yes para executar)"
  else
    log "plano exibido com ressalvas: estado do backend NÃO verificado; --yes abortará"
  fi
  exit 0
fi

# --- backend vivo: recusa por padrão -----------------------------------------
if ! LIVE_COUNT="$(backend_live_count)"; then
  die "não foi possível verificar réplicas do backend (fail-closed; veja o erro acima)"
fi
case "$LIVE_COUNT" in
  ''|*[!0-9]*) die "contagem inválida de backend (${LIVE_COUNT:-vazio}); abortando" ;;
esac
if [ "$LIVE_COUNT" -gt 0 ]; then
  if ! $ALLOW_LIVE; then
    die "backend vivo ($LIVE_COUNT réplica(s)/pod(s)) — pare o backend (janela de manutenção) ou repita com --allow-live-backend"
  fi
  log "aviso: backend possui $LIVE_COUNT réplica(s)/pod(s) pronto(s) (--allow-live-backend); o restore pode ser bloqueado por DDL ativa"
fi

# --- lock compartilhado com o backup (toda a operação) ------------------------
# Mesmo lock de scripts/backup-postgres.sh: impede cron/backup concorrente
# durante pre-backup + psql. O pre-backup abaixo recebe BACKUP_NO_LOCK=1
# porque o lock já está detido aqui (flock é por descrição de arquivo).
RESTORE_LOCKFILE="/var/lock/simplimei-postgres.lock"
mkdir -p "$(dirname "$RESTORE_LOCKFILE")" || die "não foi possível criar o diretório de lock: $(dirname "$RESTORE_LOCKFILE")"
exec 201>"$RESTORE_LOCKFILE"
if ! flock -n 201; then
  die "outro backup/restore já está em execução (lock: $RESTORE_LOCKFILE); aguarde ou remova o lock se tiver certeza"
fi

# --- pre-backup --------------------------------------------------------------
# Prefixo próprio: o dump de segurança nunca entra na rotação dos backups
# agendados (backup-projeto_es-*.sql) e nunca colide com o $DUMP_FILE.
if $NO_PRE; then
  log "pre-backup ignorado (--no-pre-backup)"
else
  if [ -x "$BACKUP_SCRIPT" ]; then
    log "pre-backup: chamando $BACKUP_SCRIPT (prefixo pre-restore-projeto_es, sob o lock deste restore)"
    BACKUP_NO_LOCK=1 BACKUP_PREFIX="pre-restore-projeto_es" "$BACKUP_SCRIPT" || die "pre-backup falhou (verifique logs acima)"
  else
    die "pre-backup recusado — script não encontrado ou não executável: $BACKUP_SCRIPT (crie-o a partir da issue #27 e torne-o executável: chmod +x)"
  fi
fi

# --- restore -----------------------------------------------------------------
log "iniciando restore a partir de $DUMP_FILE"
cat "$DUMP_FILE" | $KUBECTL -n simplimei exec -i statefulset/postgres -- psql --single-transaction -v ON_ERROR_STOP=1 -U "$PGUSER" -d projeto_es ||
  die "restore falhou (verifique logs acima; o dump pode estar incompatível ou o banco pode estar bloqueado)"

# --- pós-check ---------------------------------------------------------------
log "executando pós-check (\\dt)"
$KUBECTL -n simplimei exec statefulset/postgres -- psql -U "$PGUSER" -d projeto_es -c '\dt' ||
  die "pós-check falhou (banco não respondeu ou \\dt retornou erro)"

log "ok: restore concluído — valide /api/health/db (esperado HTTP 200) antes de liberar o tráfego"
