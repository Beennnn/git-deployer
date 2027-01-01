#!/usr/bin/env bash
# L'add-on doit repartir après un reboot de l'hôte, et s'arrêter proprement.
#   1. `startup` est une phase que le Superviseur lance au boot (« once » n'en est pas une) ;
#   2. SIGTERM pendant l'attente → sortie en code 0, avant le délai de grâce Docker (10 s) ;
#   3. SIGTERM en pleine passe → /config remis en état, puis sortie en code 0.
# Lancer : bash tests/test_arret_et_demarrage.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_SH="${RUN_SH_UNDER_TEST:-$ROOT/git-deployer/root/run.sh}"
T="$(mktemp -d)"; PID=""
cleanup() { if [ -n "$PID" ]; then kill -9 "$PID" 2>/dev/null || true; fi; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin"; export PATH="$T/bin:$PATH"
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ✅ $1"; else echo "  ❌ $1 (attendu «$3», obtenu «$2»)"; fail=1; fi; }
wait_for() { local n=0; while [ "$n" -lt 100 ]; do if "$@"; then return 0; fi; sleep 0.2; n=$((n+1)); done; return 1; }

startup="$(sed -n 's/^startup:[[:space:]]*//p' "$ROOT/git-deployer/config.yaml")"
case "$startup" in initialize|system|services|application) phase=oui ;; *) phase=non ;; esac
check "startup « $startup » est lancé au boot" "$phase" oui

cat > "$T/bin/bashio" <<'EOS'
#!/bin/bash
bashio::config() {
  case "$1" in
    repository.url) printf '%s' "$CFG_REPO" ;;
    repository.username|repository.password) printf 'x' ;;
    repository.branch) printf 'main' ;;
    deploy.subdir) printf 'config' ;;
    deploy.interval|deploy.restart_min_interval) printf '3600' ;;
    *) printf 'false' ;;
  esac
}
bashio::log.info() { echo "[info] $*" >&2; }
bashio::log.warning() { echo "[warn] $*" >&2; }
bashio::log.error() { echo "[err ] $*" >&2; }
bashio::config.require() { :; }
bashio::config.has_value() { return 0; }
bashio::exit.nok() { echo "$*" >&2; exit 1; }
source "$1"
EOS
cat > "$T/bin/curl" <<'EOS'
#!/bin/sh
url=""; data=""; prev=""
for a in "$@"; do
  [ "$prev" = -d ] && data="$a"
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
case "$url" in
  */states/input_text.ha_deployed_sha) printf '{"state":"%s"}' "$(cat "$SHA_STATE" 2>/dev/null)" ;;
  */states/input_boolean.git_deployer_run_now)
    : > "$WAITING"; printf '{"state":"%s"}' "$(cat "$RUN_NOW_STATE")" ;;
  */services/input_boolean/turn_off) echo off > "$RUN_NOW_STATE"; printf '{}' ;;
  # Assez long pour que le signal tombe entre l'écriture des fichiers et leur validation.
  */config/core/check_config) : > "$CHECKING"; sleep 2; printf '{"result":"valid"}' ;;
  */services/input_text/set_value)
    case "$data" in *ha_deployed_sha*)
      printf '%s' "$data" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p' > "$SHA_STATE" ;; esac
    printf '{}' ;;
  *) printf '{}' ;;
esac
EOS
chmod +x "$T/bin/"*

SRC="$T/src"; mkdir -p "$SRC/config" "$T/config"
git -C "$SRC" init -q -b main
git -C "$SRC" config user.email t@t; git -C "$SRC" config user.name t
echo 'a: 1' > "$SRC/config/automations.yaml"; git -C "$SRC" add -A; git -C "$SRC" commit -qm base
cp "$SRC/config/automations.yaml" "$T/config/"
export CFG_REPO="$SRC" CONFIG_DIR="$T/config" WORK_DIR="$T/work" TMP="$T/tmp"
export HA_API="http://fake/api" HA_TOKEN=x
export RESTART_OWED_FILE="$T/owed" RESTART_LAST_FILE="$T/last"
export SHA_STATE="$T/sha" RUN_NOW_STATE="$T/now" WAITING="$T/waiting" CHECKING="$T/checking"
echo off > "$RUN_NOW_STATE"

start() { RUN_NOW_POLL="$1" "$RUN_SH" > "$T/out.log" 2>&1 & PID=$!; }
stop() { # → rc, secs
  local t0=$SECONDS; kill -TERM "$PID"; rc=0; wait "$PID" || rc=$?; secs=$((SECONDS - t0)); PID=""
}

echo "→ SIGTERM pendant l'attente (pas de 15 s, comme en production)"
start 15
wait_for test -e "$WAITING" || { cat "$T/out.log"; echo "  ❌ la boucle n'attend jamais"; exit 1; }
sleep 1; stop
check "code de sortie" "$rc" 0
check "arrêt avant le délai de grâce (${secs} s)" "$([ "$secs" -lt 5 ] && echo oui || echo non)" oui

echo "→ SIGTERM en pleine passe"
echo 'a: 2' > "$SRC/config/automations.yaml"; git -C "$SRC" commit -qam v2
start 15
wait_for test -e "$CHECKING" || { cat "$T/out.log"; echo "  ❌ check_config jamais atteint"; exit 1; }
check "fichier écrit avant le signal" "$(cat "$T/config/automations.yaml")" "a: 2"
stop
check "code de sortie" "$rc" 0
check "fichier remis en état" "$(cat "$T/config/automations.yaml")" "a: 1"

if [ "$fail" != 0 ]; then tail -20 "$T/out.log"; exit 1; fi
echo "OK"
