#!/usr/bin/env bash
# Restore lógico do PostgreSQL do projeto_es — issue #27 (.github).
# Uso: scripts/restore-postgres.sh DUMP_FILE [--yes] [--no-pre-backup]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_SCRIPT="$ROOT/scripts/backup-postgres.sh"

log() { printf '[restore] %s\n' "$*"; }
die() { printf '[restore] erro: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Uso: ${0##*/} DUMP_FILE [--yes] [--no-pre-backup]

Restaura o banco projeto_es a partir de um dump SQL no StatefulSet postgres
(namespace simplimei). Sem --yes o script apenas exibe o plano (dry-run).

Opções:
  --yes              executa o restore (sem isso é dry-run)
  --no-pre-backup    não faz backup de segurança antes do restore
  --help             exibe esta ajuda
EOF
}

DUMP_FILE=""
YES=false
NO_PRE=false
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=true ;;
    --no-pre-backup) NO_PRE=true ;;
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

# --- preflight ---------------------------------------------------------------
[ -e "$DUMP_FILE" ] || die "arquivo de dump não encontrado: $DUMP_FILE"
[ -f "$DUMP_FILE" ] || die "caminho não é um arquivo regular: $DUMP_FILE"
[ -r "$DUMP_FILE" ] || die "arquivo de dump não legível: $DUMP_FILE"
[ -s "$DUMP_FILE" ] || die "arquivo de dump está vazio: $DUMP_FILE"
grep -q "^-- PostgreSQL database dump" "$DUMP_FILE" || die "arquivo não parece um dump do pg_dump (cabeçalho ausente): $DUMP_FILE"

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

# --- aviso se backend estiver vivo -------------------------------------------
READY_REPLICAS="$($KUBECTL -n simplimei get deploy/backend -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
case "$READY_REPLICAS" in
  ''|*[!0-9]*) ;;
  *)
    if [ "$READY_REPLICAS" -gt 0 ]; then
      log "aviso: backend possui $READY_REPLICAS réplica(s) pronta(s) — considere uma janela de manutenção; o restore pode ser bloqueado por DDL ativa"
    fi
    ;;
esac

# --- dry-run -----------------------------------------------------------------
if ! $YES; then
  log "dry-run: nenhuma alteração será feita"
  if $NO_PRE; then
    log "dry-run: pre-backup seria ignorado (--no-pre-backup)"
  else
    if [ -x "$BACKUP_SCRIPT" ]; then
      log "dry-run: pre-backup: $BACKUP_SCRIPT"
    else
      die "dry-run: pre-backup recusado — script não encontrado ou não executável: $BACKUP_SCRIPT (crie-o a partir da issue #27 e torne-o executável: chmod +x)"
    fi
  fi
  log "dry-run: restore: cat \"$DUMP_FILE\" | $KUBECTL -n simplimei exec -i statefulset/postgres -- psql --single-transaction -v ON_ERROR_STOP=1 -U \"$PGUSER\" -d projeto_es"
  log "dry-run: pós-check: $KUBECTL -n simplimei exec statefulset/postgres -- psql -U \"$PGUSER\" -d projeto_es -c '\\dt'"
  log "ok: plano exibido (dry-run; use --yes para executar)"
  exit 0
fi

# --- pre-backup --------------------------------------------------------------
# Prefixo próprio: o dump de segurança nunca entra na rotação dos backups
# agendados (backup-projeto_es-*.sql) e nunca colide com o $DUMP_FILE.
if $NO_PRE; then
  log "pre-backup ignorado (--no-pre-backup)"
else
  if [ -x "$BACKUP_SCRIPT" ]; then
    log "pre-backup: chamando $BACKUP_SCRIPT (prefixo pre-restore-projeto_es)"
    BACKUP_PREFIX="pre-restore-projeto_es" "$BACKUP_SCRIPT" || die "pre-backup falhou (verifique logs acima)"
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
