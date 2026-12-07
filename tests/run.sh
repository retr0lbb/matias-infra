#!/usr/bin/env bash
# Suite de testes do deploy.sh: roda o script de verdade contra um stack
# DESCARTAVEL (containers mtest-*, rede mtest_net, porta 18080), com apps de
# mentira. Nao encosta na producao. Precisa de Docker, curl e flock.
#
#   bash tests/run.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
PASS=0; FAIL=0

# --- configuracao do deploy.sh para o stack de teste -------------------------
export BASE_DIR="$WORK"
export COMPOSE_APP="$ROOT/tests/compose.test.yml"
export ACTIVE_CONF="$WORK/nginx/conf.d/active.conf"
export NAME_PREFIX=mtest NETWORK=mtest_net
export FRONT_PUBLIC_URL="http://127.0.0.1:18080/"
export MIGRATE_CMD=true
export HEALTH_TIMEOUT=40 POST_CHECK_SETTLE=2 POST_CHECK_TRIES=6 POST_CHECK_OK=3 POST_CHECK_INTERVAL=1
export LOCK_FILE="$WORK/deploy.lock"
unset DEPLOY_TEST_HOOK_AFTER_SWITCH

DEPLOY="$ROOT/deploy.sh"

# --- helpers -------------------------------------------------------------------
ok()  { echo "    ok   $*"; PASS=$((PASS + 1)); }
bad() { echo "    FAIL $*"; FAIL=$((FAIL + 1)); }
check() {  # check "descricao" comando...
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}
assert_eq() {  # assert_eq "descricao" esperado obtido
  if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1 (esperado '$2', veio '$3')"; fi
}
section() { echo; echo "== $*"; }

active()      { grep -E "^upstream[[:space:]]+matias_$1[[:space:]]" "$ACTIVE_CONF" | sed -E 's/.*-(blue|green):.*/\1/'; }
running()     { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }
exists()      { docker inspect "$1" >/dev/null 2>&1; }
image_tag()   { docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null | sed 's/.*://'; }
public_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$FRONT_PUBLIC_URL"; }
other()       { if [[ "$1" == blue ]]; then echo green; else echo blue; fi; }

deploy_rc() {  # roda o deploy.sh e devolve o codigo de saida; log em $WORK/last.log
  "$DEPLOY" "$@" >"$WORK/last.log" 2>&1
  local rc=$?
  echo "$rc"
}
show_log() { sed 's/^/      | /' "$WORK/last.log"; }

compose_t() {  # compose_t cor [tags...] -- args
  local color="$1"; shift
  COLOR="$color" docker compose -p "mtest-$color" -f "$COMPOSE_APP" "$@"
}

cleanup() {
  docker rm -f mtest-nginx mtest-backend-blue mtest-backend-green mtest-front-blue mtest-front-green >/dev/null 2>&1
  docker network rm mtest_net >/dev/null 2>&1
  docker rmi -f mtest-dummy:v1 mtest-dummy:v2 mtest-dummy:v3 mtest-dummy:v4 mtest-dummy:bad >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- preparacao ----------------------------------------------------------------
section "preparacao: imagens de mentira, rede, nginx e cor blue"
for t in v1 v2 v3 v4; do
  docker build -q --build-arg MODE=good -t "mtest-dummy:$t" "$ROOT/tests/dummy" >/dev/null || { echo "build $t falhou"; exit 1; }
done
docker build -q --build-arg MODE=unhealthy -t mtest-dummy:bad "$ROOT/tests/dummy" >/dev/null || { echo "build bad falhou"; exit 1; }

docker network create mtest_net >/dev/null || { echo "nao criei a rede"; exit 1; }
mkdir -p "$WORK/nginx/conf.d"
cp "$ROOT/tests/nginx/test.conf" "$WORK/nginx/conf.d/test.conf"
cat > "$ACTIVE_CONF" <<'EOF'
upstream matias_backend { server mtest-backend-blue:3000; }
upstream matias_front   { server mtest-front-blue:3000; }
EOF

BACK_TAG=v1 FRONT_TAG=v1 compose_t blue up -d --wait >/dev/null || { echo "nao subi o blue inicial"; exit 1; }
docker run -d --name mtest-nginx --network mtest_net -p 127.0.0.1:18080:80 \
  -v "$WORK/nginx/conf.d:/etc/nginx/conf.d:ro" nginx:stable-alpine >/dev/null || { echo "nao subi o nginx"; exit 1; }
sleep 2
assert_eq "estado inicial: backend em blue" blue "$(active backend)"
assert_eq "estado inicial: front em blue" blue "$(active front)"
assert_eq "o proxy de teste responde 200" 200 "$(public_code)"

# --- cenarios ------------------------------------------------------------------
section "1. deploy saudavel do backend troca a cor"
rc=$(deploy_rc deploy backend v2); [[ $rc != 0 ]] && show_log
assert_eq "codigo de saida" 0 "$rc"
assert_eq "backend agora em green" green "$(active backend)"
assert_eq "front nao foi tocado (blue)" blue "$(active front)"
assert_eq "green roda a tag v2" v2 "$(image_tag mtest-backend-green)"
check "blue antigo foi parado" bash -c "! docker inspect -f '{{.State.Running}}' mtest-backend-blue | grep -q true"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "2. deploy do front e independente do backend"
rc=$(deploy_rc deploy front v2); [[ $rc != 0 ]] && show_log
assert_eq "codigo de saida" 0 "$rc"
assert_eq "front agora em green" green "$(active front)"
assert_eq "backend continua em green" green "$(active backend)"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "3. imagem que nao fica saudavel nao troca nada"
before="$(cat "$ACTIVE_CONF")"
rc=$(deploy_rc deploy backend bad)
assert_eq "codigo de saida 1 (falhou antes da troca)" 1 "$rc"
assert_eq "active.conf intacto" "$before" "$(cat "$ACTIVE_CONF")"
check "backend antigo (green, v2) segue rodando" running mtest-backend-green
assert_eq "tag em producao continua v2" v2 "$(image_tag mtest-backend-green)"
check "cor nova removida" bash -c "! docker inspect mtest-backend-blue >/dev/null 2>&1"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "4. migration que falha aborta antes de subir qualquer coisa"
before="$(cat "$ACTIVE_CONF")"
rc=$(MIGRATE_CMD=false deploy_rc deploy backend v3)
assert_eq "codigo de saida 1" 1 "$rc"
assert_eq "active.conf intacto" "$before" "$(cat "$ACTIVE_CONF")"
check "nenhum container novo foi criado" bash -c "! docker inspect mtest-backend-blue >/dev/null 2>&1"

section "5. falha DEPOIS da troca volta sozinho (rollback automatico)"
before="$(cat "$ACTIVE_CONF")"
newc="$(other "$(active backend)")"
rc=$(DEPLOY_TEST_HOOK_AFTER_SWITCH="docker exec mtest-backend-$newc touch /tmp/fail" deploy_rc deploy backend v3)
assert_eq "codigo de saida 2 (voltou sozinho)" 2 "$rc"
assert_eq "active.conf restaurado" "$before" "$(cat "$ACTIVE_CONF")"
assert_eq "backend antigo segue em producao (v2)" v2 "$(image_tag "mtest-backend-$(active backend)")"
assert_eq "site continua respondendo" 200 "$(public_code)"
check "cor nova removida" bash -c "! docker inspect mtest-backend-$newc >/dev/null 2>&1"

section "6. nginx -t invalido aborta sem recarregar"
echo "diretiva_inexistente on;" > "$WORK/nginx/conf.d/zz-broken.conf"
before="$(cat "$ACTIVE_CONF")"
rc=$(deploy_rc deploy backend v3)
rm -f "$WORK/nginx/conf.d/zz-broken.conf"
assert_eq "codigo de saida 1" 1 "$rc"
assert_eq "active.conf restaurado" "$before" "$(cat "$ACTIVE_CONF")"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "7. depois das falhas, um deploy saudavel funciona"
cur="$(active backend)"
rc=$(deploy_rc deploy backend v3); [[ $rc != 0 ]] && show_log
assert_eq "codigo de saida" 0 "$rc"
assert_eq "backend trocou de cor" "$(other "$cur")" "$(active backend)"
assert_eq "nova cor roda v3" v3 "$(image_tag "mtest-backend-$(active backend)")"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "8. rollback manual volta para a versao anterior"
cur="$(active backend)"
rc=$(deploy_rc rollback backend); [[ $rc != 0 ]] && show_log
assert_eq "codigo de saida" 0 "$rc"
assert_eq "backend voltou de cor" "$(other "$cur")" "$(active backend)"
assert_eq "voltou para a versao v2" v2 "$(image_tag "mtest-backend-$(active backend)")"
check "versao ruim (v3) foi parada" bash -c "! docker inspect -f '{{.State.Running}}' mtest-backend-$cur | grep -q true"
assert_eq "site continua respondendo" 200 "$(public_code)"

section "9. dois deploys ao mesmo tempo: o segundo e recusado"
( exec 9>"$LOCK_FILE"; flock 9; exec sleep 8 ) &
holder=$!
sleep 1
rc=$(deploy_rc deploy backend v4)
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "codigo de saida 4" 4 "$rc"

section "10. uso incorreto"
assert_eq "servico invalido -> 3" 3 "$(deploy_rc deploy nada v1)"
assert_eq "tag invalida -> 3" 3 "$(deploy_rc deploy backend 'v1;rm')"
assert_eq "sem argumentos -> 3" 3 "$(deploy_rc)"
check "status roda" "$DEPLOY" status

# --- resumo --------------------------------------------------------------------
echo
echo "resultado: $PASS ok, $FAIL falhas"
[[ $FAIL -eq 0 ]]
