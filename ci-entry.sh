#!/usr/bin/env bash
# ci-entry.sh - COMANDO FORCADO da chave SSH usada pelo GitHub Actions.
#
# No ~/.ssh/authorized_keys do usuario deploy, a chave do CI fica assim:
#   restrict,command="/opt/matias/ci-entry.sh" ssh-ed25519 AAAA... github-actions-matias
# O "restrict" desliga terminal, port forwarding e agente. O "command" faz o sshd
# ignorar o que o cliente pediu e rodar SO este script; o pedido original chega
# em SSH_ORIGINAL_COMMAND, e aqui so passam tres formatos:
#   deploy <backend|front> <tag>   |   rollback <backend|front>   |   status
set -Eeuo pipefail

BASE_DIR="${BASE_DIR:-/opt/matias}"
LOG="${LOG:-$BASE_DIR/deploy-ci.log}"
cmd="${SSH_ORIGINAL_COMMAND:-}"

log() { printf '%s [ci-entry] %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

if [[ "$cmd" =~ ^deploy\ (backend|front)\ ([A-Za-z0-9._-]{1,128})$ ]]; then
  args=(deploy "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")
elif [[ "$cmd" =~ ^rollback\ (backend|front)$ ]]; then
  args=(rollback "${BASH_REMATCH[1]}")
elif [[ "$cmd" == "status" ]]; then
  args=(status)
else
  safe="${cmd//[^[:print:]]/?}"
  log "RECUSADO: '${safe:0:100}'"
  echo "ci-entry: comando nao permitido" >&2
  exit 3
fi

log "executando: ${args[*]}"
cd "$BASE_DIR"
set +e
"$BASE_DIR/deploy.sh" "${args[@]}"
rc=$?
set -e
log "terminou com codigo $rc"
exit "$rc"
