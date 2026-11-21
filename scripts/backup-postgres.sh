#!/usr/bin/env bash
# Backup lógico do PostgreSQL do projeto_es — issue #27 (.github).
# Uso: scripts/backup-postgres.sh [--backup-dir <dir>] [--retention <dias>] [--remote <target>]
set -euo pipefail
umask 077

BACKUP_DIR="${BACKUP_DIR:-/var/backups/simplimei-postgres}"
RETENTION="${RETENTION:-7}"
BACKUP_REMOTE="${BACKUP_REMOTE:-}"
BACKUP_PREFIX="${BACKUP_PREFIX:-backup-projeto_es}"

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

Variáveis de ambiente equivalentes: BACKUP_DIR, RETENTION, BACKUP_REMOTE, BACKUP_PREFIX.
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
RETENTION=$((10#$RETENTION))

case "$BACKUP_PREFIX" in
  ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) die "BACKUP_PREFIX deve começar com letra ou dígito e conter só letras, dígitos, ponto, _ e - (recebido: '$BACKUP_PREFIX')" ;;
esac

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
  die "kubectl não consegue falar com o cluster (verifique KUBECONFIG=${KUBECONFIG:-<não definido>} e o serviço K3s)"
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

LOCKFILE="/var/lock/simplimei-postgres.lock"
# BACKUP_NO_LOCK=1 é interno: o restore já detém este lock durante toda a
# operação (pre-backup + psql) e repassa a variável ao chamar este script.
if [ -z "${BACKUP_NO_LOCK:-}" ]; then
  mkdir -p "$(dirname "$LOCKFILE")" || die "não foi possível criar diretório do lock: $(dirname "$LOCKFILE")"
  exec 200>"$LOCKFILE"
  if ! flock -n 200; then
    die "outro backup/restore já está em execução (lock: $LOCKFILE); aguarde ou remova o lock se tiver certeza"
  fi
fi

PGUSER="$($KUBECTL -n simplimei get secret simplimei-backend -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)" ||
  die "não foi possível ler POSTGRES_USER do secret simplimei-backend"
[ -n "$PGUSER" ] || die "POSTGRES_USER está vazio no secret simplimei-backend"

if ! $KUBECTL -n simplimei exec statefulset/postgres -- pg_isready -U "$PGUSER" -d projeto_es >/dev/null 2>&1; then
  die "PostgreSQL não está pronto para aceitar conexões no banco projeto_es"
fi

TIMESTAMP="$(date -u +%Y-%m-%dT%H%M%SZ)"
DUMP_FILE="$BACKUP_DIR/${BACKUP_PREFIX}-$TIMESTAMP.sql"
TMP_DUMP="$DUMP_FILE.tmp"
log "iniciando dump para $DUMP_FILE"

if ! $KUBECTL -n simplimei exec statefulset/postgres -- pg_dump -U "$PGUSER" -d projeto_es --clean --if-exists > "$TMP_DUMP"; then
  rm -f "$TMP_DUMP"
  die "pg_dump falhou — arquivo temporário removido (verifique logs acima e a conectividade com o PostgreSQL)"
fi

if [ ! -s "$TMP_DUMP" ]; then
  rm -f "$TMP_DUMP"
  die "dump gerado está vazio — arquivo temporário removido"
fi

if ! grep -q "^-- PostgreSQL database dump" "$TMP_DUMP"; then
  rm -f "$TMP_DUMP"
  die "dump não contém o cabeçalho esperado do pg_dump — arquivo temporário removido"
fi

tail -n 20 "$TMP_DUMP" | grep -q "^-- PostgreSQL database dump complete$" || { rm -f "$TMP_DUMP"; die "dump incompleto (rodapé ausente) — arquivo temporário removido"; }

mv "$TMP_DUMP" "$DUMP_FILE"
chmod 600 "$DUMP_FILE"

# Rotação local: mantém os $RETENTION dumps mais recentes deste prefixo.
# (O pre-backup do restore usa prefixo próprio e nunca expulsa backups agendados.)
PRUNE_LIST="$(ls -1t "$BACKUP_DIR"/"${BACKUP_PREFIX}"-*.sql 2>/dev/null | tail -n +$((RETENTION + 1)))"
if [ -n "$PRUNE_LIST" ]; then
  printf '%s\n' "$PRUNE_LIST" | xargs -r -d '\n' rm -f --
  log "rotação: mantidos $RETENTION dumps mais recentes (prefixo $BACKUP_PREFIX)"
fi

# Cópia remota opcional (exige rsync ou scp somente quando BACKUP_REMOTE está definido).
# SSH em BatchMode + timeout para nunca travar o cron sem TTY.
if [ -n "$BACKUP_REMOTE" ]; then
  command -v rsync >/dev/null 2>&1 || command -v scp >/dev/null 2>&1 || die "rsync ou scp é obrigatório para cópia remota (instale um dos dois)"
  log "copiando dump para $BACKUP_REMOTE"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a -e "ssh -o BatchMode=yes -o ConnectTimeout=15" "$DUMP_FILE" "$BACKUP_REMOTE/" ||
      die "rsync falhou para $BACKUP_REMOTE (verifique chave SSH, conectividade e que o diretório remoto existe)"
  else
    scp -o BatchMode=yes -o ConnectTimeout=15 "$DUMP_FILE" "$BACKUP_REMOTE/" ||
      die "scp falhou para $BACKUP_REMOTE (verifique chave SSH, conectividade e permissões de escrita)"
  fi
fi

RETAINED="$(ls -1 "$BACKUP_DIR"/"${BACKUP_PREFIX}"-*.sql 2>/dev/null | wc -l)"
log "ok: dump concluído em $DUMP_FILE ($RETAINED dump(s) retido(s) em $BACKUP_DIR)"
