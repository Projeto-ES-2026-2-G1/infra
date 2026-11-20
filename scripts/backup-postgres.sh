#!/usr/bin/env bash
# Backup lógico do PostgreSQL do projeto_es — issue #27 (.github).
# Uso: scripts/backup-postgres.sh [--backup-dir <dir>] [--retention <dias>] [--remote <target>]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/simplimei-postgres}"
RETENTION="${RETENTION:-7}"
BACKUP_REMOTE="${BACKUP_REMOTE:-}"

log() { printf '[backup] %s\n' "$*"; }
die() { printf '[backup] erro: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Uso: ${0##*/} [opções]

Realiza dump lógico do banco projeto_es no StatefulSet postgres do namespace simplimei.

Opções:
  --backup-dir <dir>   diretório local de dumps (padrão: /var/backups/simplimei-postgres)
  --retention <dias>   número de dumps a reter (padrão: 7)
  --remote <target>    destino rsync/scp opcional, ex.: user@host:/path/backups
  --help               exibe esta ajuda

Variáveis de ambiente equivalentes: BACKUP_DIR, RETENTION, BACKUP_REMOTE.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --backup-dir)
      [ "$#" -ge 2 ] || die "--backup-dir exige um argumento"
      BACKUP_DIR="$2"
      shift 2
      ;;
    --retention)
      [ "$#" -ge 2 ] || die "--retention exige um argumento"
      RETENTION="$2"
      shift 2
      ;;
    --remote)
      [ "$#" -ge 2 ] || die "--remote exige um argumento"
      BACKUP_REMOTE="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "opção desconhecida: $1 (use --help)"
      ;;
  esac
done

case "$RETENTION" in
  ''|*[!0-9]*) die "RETENTION deve ser um número inteiro positivo (recebido: '$RETENTION')" ;;
esac
[ "$RETENTION" -ge 1 ] || die "RETENTION deve ser >= 1 (recebido: $RETENTION)"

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
command -v df >/dev/null 2>&1 || die "df é obrigatório (instale coreutils)"

if ! $KUBECTL version >/dev/null 2>&1; then
  die "kubectl não consegue falar com o cluster (verifique KUBECONFIG=$KUBECONFIG e o serviço K3s)"
fi

if ! $KUBECTL -n simplimei get secret simplimei-backend >/dev/null 2>&1; then
  die "secret 'simplimei-backend' não encontrado no namespace simplimei (crie o secret antes de executar o backup)"
fi

if ! $KUBECTL -n simplimei get statefulset postgres >/dev/null 2>&1; then
  die "statefulset 'postgres' não encontrado no namespace simplimei (verifique se o postgres está deployado)"
fi

mkdir -p "$BACKUP_DIR" || die "não foi possível criar o diretório de backup: $BACKUP_DIR"

# Alerta de espaço em disco: o dump é escrito no mesmo volume do node,
# então encher o disco derruba o nó/pod. Avisa quando o uso passa de 80%.
USAGE_PCT="$(df -P "$BACKUP_DIR" | awk 'NR==2 {gsub(/%/,""); print $5}')"
if [ "${USAGE_PCT:-0}" -ge 80 ]; then
  log "aviso: disco do diretório de backup está ${USAGE_PCT}% cheio — abortando para evitar encher o nó"
  die "espaço insuficiente em $BACKUP_DIR (uso: ${USAGE_PCT}%)"
fi

LOCKFILE="$BACKUP_DIR/.backup-postgres.lock"
exec 200>"$LOCKFILE"
if ! flock -n 200; then
  die "outro backup já está em execução (lock: $LOCKFILE); aguarde ou remova o lock se tiver certeza"
fi

PGUSER="$($KUBECTL -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)" ||
  die "não foi possível ler POSTGRES_USER do secret simplimei-backend"
[ -n "$PGUSER" ] || die "POSTGRES_USER está vazio no secret simplimei-backend"

if ! $KUBECTL -n simplimei exec statefulset/postgres -- pg_isready -U "$PGUSER" -d projeto_es >/dev/null 2>&1; then
  die "PostgreSQL não está pronto para aceitar conexões no banco projeto_es"
fi

TIMESTAMP="$(date -u +%Y-%m-%dT%H%M%SZ)"
DUMP_FILE="$BACKUP_DIR/backup-projeto_es-$TIMESTAMP.sql"
log "iniciando dump para $DUMP_FILE"

$KUBECTL -n simplimei exec statefulset/postgres -- pg_dump -U "$PGUSER" -d projeto_es --clean --if-exists > "$DUMP_FILE" ||
  die "pg_dump falhou (verifique logs acima e a conectividade com o PostgreSQL)"

if [ ! -s "$DUMP_FILE" ]; then
  rm -f "$DUMP_FILE"
  die "dump gerado está vazio — arquivo removido"
fi

if ! grep -q "^-- PostgreSQL database dump" "$DUMP_FILE"; then
  rm -f "$DUMP_FILE"
  die "dump não contém o cabeçalho esperado do pg_dump — arquivo removido"
fi

chmod 600 "$DUMP_FILE"

# Rotação local: mantém os $RETENTION dumps mais recentes.
PRUNE_LIST="$(ls -1t "$BACKUP_DIR"/backup-projeto_es-*.sql 2>/dev/null | tail -n +$((RETENTION + 1)))"
if [ -n "$PRUNE_LIST" ]; then
  printf '%s\n' "$PRUNE_LIST" | xargs -r rm -f
  log "rotação: mantidos $RETENTION dumps mais recentes"
fi

# Cópia remota opcional (exige rsync ou scp somente quando BACKUP_REMOTE está definido).
if [ -n "$BACKUP_REMOTE" ]; then
  command -v rsync >/dev/null 2>&1 || command -v scp >/dev/null 2>&1 || die "rsync ou scp é obrigatório para cópia remota (instale um dos dois)"
  log "copiando dump para $BACKUP_REMOTE"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a "$DUMP_FILE" "$BACKUP_REMOTE/" ||
      die "rsync falhou para $BACKUP_REMOTE (verifique conectividade SSH, permissões e que o diretório remoto existe)"
  else
    scp "$DUMP_FILE" "$BACKUP_REMOTE/" ||
      die "scp falhou para $BACKUP_REMOTE (verifique conectividade SSH e permissões de escrita)"
  fi
fi

RETAINED="$(ls -1 "$BACKUP_DIR"/backup-projeto_es-*.sql 2>/dev/null | wc -l)"
log "ok: dump concluído em $DUMP_FILE ($RETAINED dump(s) retido(s) em $BACKUP_DIR)"
