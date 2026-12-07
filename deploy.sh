#!/usr/bin/env bash
# deploy.sh - blue-green por servico (backend | front) em uma VPS, com rollback.
#
# Uso:
#   ./deploy.sh deploy   <backend|front> <tag>   sobe a cor inativa, troca o trafego
#   ./deploy.sh rollback <backend|front>         volta para a cor anterior
#   ./deploy.sh status                           mostra cores ativas e containers
#
# Codigos de saida (o CI usa isto):
#   0  sucesso
#   1  falhou ANTES da troca de trafego (nada mudou; a versao antiga segue no ar)
#   2  falhou DEPOIS da troca e voltou sozinho para a versao anterior
#   3  uso incorreto ou configuracao invalida
#   4  outro deploy em andamento
#   5  falhou e NAO conseguiu voltar (intervencao manual)
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Configuracao (tudo pode ser sobrescrito por variavel de ambiente; os testes
# usam isso para rodar contra um stack descartavel)
# ---------------------------------------------------------------------------
BASE_DIR="${BASE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# shellcheck disable=SC1091
if [[ -f "$BASE_DIR/.env" ]]; then set -a; . "$BASE_DIR/.env"; set +a; fi  # GHCR_OWNER, PUBLIC_URL

NAME_PREFIX="${NAME_PREFIX:-matias}"
NETWORK="${NETWORK:-matias_net}"
NGINX_CONTAINER="${NGINX_CONTAINER:-${NAME_PREFIX}-nginx}"
COMPOSE_APP="${COMPOSE_APP:-$BASE_DIR/compose.app.yml}"
ACTIVE_CONF="${ACTIVE_CONF:-$BASE_DIR/nginx/conf.d/active.conf}"
UPSTREAM_BACKEND="${UPSTREAM_BACKEND:-matias_backend}"
UPSTREAM_FRONT="${UPSTREAM_FRONT:-matias_front}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-120}"          # segundos para a cor nova ficar saudavel
POST_CHECK_SETTLE="${POST_CHECK_SETTLE:-2}"      # espera depois do reload (workers antigos ainda podem atender)
POST_CHECK_TRIES="${POST_CHECK_TRIES:-8}"        # tentativas no maximo, depois da troca
POST_CHECK_OK="${POST_CHECK_OK:-3}"              # sucessos CONSECUTIVOS exigidos
POST_CHECK_INTERVAL="${POST_CHECK_INTERVAL:-3}"  # segundos entre as tentativas
BACKEND_PROXY_URL="${BACKEND_PROXY_URL:-http://127.0.0.1:8081/health}"  # executado DENTRO do nginx
FRONT_PUBLIC_URL="${FRONT_PUBLIC_URL:-${PUBLIC_URL:-}}"                 # executado no host
LOCK_FILE="${LOCK_FILE:-/tmp/${NAME_PREFIX}-deploy.lock}"
STOP_OLD="${STOP_OLD:-1}"                        # 1 = para a cor antiga depois do sucesso

# ---------------------------------------------------------------------------
log() { printf '%s [deploy] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERRO: $1"; exit "${2:-1}"; }

usage() {
  sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 3
}

# ---------------------------------------------------------------------------
# Servicos
# ---------------------------------------------------------------------------
set_service() {
  case "$1" in
    backend) SVC=backend; COMPOSE_SVC=backend;  TAG_VAR=BACK_TAG;  SMOKE_PATH=/health ;;
    front)   SVC=front;   COMPOSE_SVC=frontend; TAG_VAR=FRONT_TAG; SMOKE_PATH=/ ;;
    *) die "servico invalido: '$1' (use backend ou front)" 3 ;;
  esac
}

container_name() { printf '%s-%s-%s' "$NAME_PREFIX" "$SVC" "$1"; }   # $1 = cor
other_color()    { if [[ "$1" == blue ]]; then echo green; else echo blue; fi; }

# ---------------------------------------------------------------------------
# Estado: qual cor esta ativa (vem do active.conf)
# ---------------------------------------------------------------------------
parse_color() {  # $1 = nome do upstream
  local c
  c=$(grep -E "^[[:space:]]*upstream[[:space:]]+$1[[:space:]]" "$ACTIVE_CONF" 2>/dev/null \
        | head -1 | sed -E 's/.*-(blue|green):[0-9]+.*/\1/') || true
  [[ "$c" == blue || "$c" == green ]] || return 1
  printf '%s\n' "$c"
}

read_colors() {
  [[ -f "$ACTIVE_CONF" ]] || die "nao achei $ACTIVE_CONF (copie do active.conf.example)" 3
  BACKEND_COLOR=$(parse_color "$UPSTREAM_BACKEND") || die "nao consegui ler a cor de '$UPSTREAM_BACKEND' em $ACTIVE_CONF" 3
  FRONT_COLOR=$(parse_color "$UPSTREAM_FRONT")     || die "nao consegui ler a cor de '$UPSTREAM_FRONT' em $ACTIVE_CONF" 3
}

write_active_conf() {  # $1 = cor do backend, $2 = cor do front (escrita atomica: tmp + mv)
  local tmp="${ACTIVE_CONF}.tmp.$$"
  cat > "$tmp" <<EOF
# GERENCIADO PELO deploy.sh - nao edite a mao (e estado, nao esta no Git).
upstream ${UPSTREAM_BACKEND} { server ${NAME_PREFIX}-backend-$1:3000; }
upstream ${UPSTREAM_FRONT}   { server ${NAME_PREFIX}-front-$2:3000; }
EOF
  mv -f "$tmp" "$ACTIVE_CONF"
}

restore_conf() {
  local tmp="${ACTIVE_CONF}.tmp.$$"
  cp -f "${ACTIVE_CONF}.prev" "$tmp" && mv -f "$tmp" "$ACTIVE_CONF"
}

# ---------------------------------------------------------------------------
# Docker / nginx
# ---------------------------------------------------------------------------
compose_app() {  # $1 = cor; o resto vai para o docker compose
  local color="$1"; shift
  COLOR="$color" docker compose -p "${NAME_PREFIX}-${color}" -f "$COMPOSE_APP" "$@"
}

nginx_reload() { docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null 2>&1; }

smoke_direct() {  # $1 = container; testa da rede do nginx, sem passar pelo proxy
  docker exec "$NGINX_CONTAINER" wget -q -O /dev/null -T 5 "http://$1:3000${SMOKE_PATH}" >/dev/null 2>&1
}

proxy_check() {
  if [[ "$SVC" == backend ]]; then
    docker exec "$NGINX_CONTAINER" wget -q -O /dev/null -T 5 "$BACKEND_PROXY_URL"
  else
    curl -fsS -o /dev/null --max-time 10 "$FRONT_PUBLIC_URL"
  fi
}

# Depois de um "nginx -s reload" os workers ANTIGOS ainda atendem por um instante.
# Um unico sucesso logo apos o reload pode ser a versao antiga respondendo, entao:
# (1) esperamos o reload assentar e (2) exigimos varios sucessos SEGUIDOS.
verify_via_proxy() {
  local i ok=0
  sleep "$POST_CHECK_SETTLE"
  for ((i = 1; i <= POST_CHECK_TRIES; i++)); do
    if proxy_check >/dev/null 2>&1; then
      ok=$((ok + 1))
      if ((ok >= POST_CHECK_OK)); then return 0; fi
    else
      ok=0
    fi
    sleep "$POST_CHECK_INTERVAL"
  done
  return 1
}

wait_healthy() {  # $1 = container, $2 = timeout
  local name="$1" timeout="$2" t=0 st
  while ((t < timeout)); do
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || echo missing)
    [[ "$st" == healthy ]] && return 0
    sleep 2; t=$((t + 2))
  done
  return 1
}

cleanup_new() {  # remove a cor nova que falhou (para e apaga o container)
  compose_app "$NEW" rm -sf "$COMPOSE_SVC" >/dev/null 2>&1 || true
}

acquire_lock() {
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "outro deploy esta em andamento ($LOCK_FILE)" 4
}

# ---------------------------------------------------------------------------
# Troca de trafego. Retornos:
#   0  trocou e a verificacao passou
#   10 nginx -t/reload falhou (conf restaurada; nada mudou)
#   11 a verificacao falhou (conf restaurada e a versao anterior respondendo)
#   12 nao conseguiu restaurar
# ---------------------------------------------------------------------------
switch_traffic() {  # $1 = cor nova do servico atual
  local new="$1" nb nf out
  if [[ "$SVC" == backend ]]; then nb="$new"; nf="$FRONT_COLOR"; else nb="$BACKEND_COLOR"; nf="$new"; fi

  cp -f "$ACTIVE_CONF" "${ACTIVE_CONF}.prev"
  write_active_conf "$nb" "$nf"

  if ! out=$(docker exec "$NGINX_CONTAINER" nginx -t 2>&1); then
    log "nginx -t falhou:"; printf '%s\n' "$out" >&2
    restore_conf
    return 10
  fi
  if ! nginx_reload; then
    restore_conf
    nginx_reload || return 12
    return 10
  fi
  log "trafego de '$SVC' agora em $new"

  # Gancho SO PARA TESTES: simula uma falha logo depois da troca.
  if [[ -n "${DEPLOY_TEST_HOOK_AFTER_SWITCH:-}" ]]; then bash -c "$DEPLOY_TEST_HOOK_AFTER_SWITCH" || true; fi

  if verify_via_proxy; then return 0; fi

  log "verificacao pos-troca FALHOU; voltando para a versao anterior"
  restore_conf
  nginx_reload || return 12
  verify_via_proxy || return 12
  return 11
}

run_migrations() {  # $1 = tag
  if [[ -n "${MIGRATE_CMD:-}" ]]; then bash -c "$MIGRATE_CMD"; return; fi
  : "${GHCR_OWNER:?defina GHCR_OWNER no .env}"
  log "rodando migrations (matias-migrate:$1)..."
  docker run --rm --network "$NETWORK" --env-file "$BASE_DIR/env/backend.env" \
    "ghcr.io/${GHCR_OWNER}/matias-migrate:$1"
}

require_nginx() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$NGINX_CONTAINER" 2>/dev/null || echo false)" == true ]] \
    || die "o container $NGINX_CONTAINER nao esta rodando" 3
}

# ---------------------------------------------------------------------------
# Comandos
# ---------------------------------------------------------------------------
cmd_deploy() {
  local svc="$1" tag="$2" cur rc
  set_service "$svc"
  [[ "$tag" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || die "tag invalida: '$tag'" 3
  if [[ "$SVC" == front && -z "$FRONT_PUBLIC_URL" ]]; then
    die "defina PUBLIC_URL (ou FRONT_PUBLIC_URL) no .env para verificar o front" 3
  fi

  acquire_lock
  require_nginx
  read_colors
  if [[ "$SVC" == backend ]]; then cur="$BACKEND_COLOR"; else cur="$FRONT_COLOR"; fi
  NEW=$(other_color "$cur")
  log "deploy $SVC:$tag ($cur -> $NEW)"

  if [[ "$SVC" == backend ]]; then
    run_migrations "$tag" || die "migrations falharam; nada foi alterado" 1
  fi

  export "$TAG_VAR=$tag"
  log "subindo $(container_name "$NEW") e esperando ficar saudavel (ate ${HEALTH_TIMEOUT}s)..."
  if ! compose_app "$NEW" up -d --wait --wait-timeout "$HEALTH_TIMEOUT" "$COMPOSE_SVC"; then
    log "a cor nova nao ficou saudavel; ultimas linhas do log:"
    docker logs --tail 30 "$(container_name "$NEW")" 2>&1 || true
    cleanup_new
    die "deploy abortado; a versao anterior segue no ar" 1
  fi

  if ! smoke_direct "$(container_name "$NEW")"; then
    cleanup_new
    die "smoke test direto falhou; a versao anterior segue no ar" 1
  fi

  rc=0; switch_traffic "$NEW" || rc=$?
  case "$rc" in
    0)  ;;
    10) cleanup_new; die "troca abortada (nginx); nada mudou" 1 ;;
    11) cleanup_new; die "rollback automatico concluido; versao anterior no ar" 2 ;;
    *)  die "FALHA GRAVE: nao consegui restaurar a versao anterior; intervencao manual" 5 ;;
  esac

  if [[ "$STOP_OLD" == 1 ]]; then
    docker stop -t 30 "$(container_name "$cur")" >/dev/null 2>&1 || true
    log "$(container_name "$cur") parado (segue disponivel para rollback)"
  fi
  log "deploy concluido: $SVC:$tag ativo em $NEW"
}

cmd_rollback() {
  local svc="$1" cur old name rc
  set_service "$svc"
  if [[ "$SVC" == front && -z "$FRONT_PUBLIC_URL" ]]; then
    die "defina PUBLIC_URL (ou FRONT_PUBLIC_URL) no .env para verificar o front" 3
  fi
  acquire_lock
  require_nginx
  read_colors
  if [[ "$SVC" == backend ]]; then cur="$BACKEND_COLOR"; else cur="$FRONT_COLOR"; fi
  old=$(other_color "$cur")
  name=$(container_name "$old")

  docker inspect "$name" >/dev/null 2>&1 || die "$name nao existe; nao ha versao anterior para voltar" 1
  log "rollback $SVC: $cur -> $old (imagem $(docker inspect -f '{{.Config.Image}}' "$name"))"

  docker start "$name" >/dev/null || die "nao consegui iniciar $name" 1
  if ! wait_healthy "$name" "$HEALTH_TIMEOUT"; then
    docker stop -t 10 "$name" >/dev/null 2>&1 || true
    die "$name nao ficou saudavel; nada mudou" 1
  fi
  if ! smoke_direct "$name"; then
    docker stop -t 10 "$name" >/dev/null 2>&1 || true
    die "smoke test de $name falhou; nada mudou" 1
  fi

  rc=0; switch_traffic "$old" || rc=$?
  case "$rc" in
    0)  ;;
    10) docker stop -t 10 "$name" >/dev/null 2>&1 || true; die "troca abortada (nginx); nada mudou" 1 ;;
    11) docker stop -t 10 "$name" >/dev/null 2>&1 || true; die "a versao anterior tambem falhou; voltei para a atual" 2 ;;
    *)  die "FALHA GRAVE: nao consegui restaurar; intervencao manual" 5 ;;
  esac

  if [[ "$STOP_OLD" == 1 ]]; then
    docker stop -t 30 "$(container_name "$cur")" >/dev/null 2>&1 || true
  fi
  log "rollback concluido: $SVC ativo em $old"
}

cmd_status() {
  read_colors
  printf 'backend ativo: %s\nfront   ativo: %s\n\n' "$BACKEND_COLOR" "$FRONT_COLOR"
  docker ps -a --filter "name=^${NAME_PREFIX}-(backend|front)-(blue|green)$" \
    --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
}

# ---------------------------------------------------------------------------
main() {
  command -v docker >/dev/null || die "docker nao encontrado" 3
  case "${1:-}" in
    deploy)   [[ $# -eq 3 ]] || usage; cmd_deploy "$2" "$3" ;;
    rollback) [[ $# -eq 2 ]] || usage; cmd_rollback "$2" ;;
    status)   [[ $# -eq 1 ]] || usage; cmd_status ;;
    *)        usage ;;
  esac
}

main "$@"
