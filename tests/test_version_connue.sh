#!/usr/bin/env bash
# find_known_commit : un contenu live déjà vu par git doit être reconnu, code retour compris.
# Régression du 2026-12-24 : le commit était trouvé, mais SIGPIPE + pipefail rendaient 141.
# L'historique est long et la correspondance tout au début : c'est ce qui déclenche SIGPIPE.
set -euo pipefail
cd "$(dirname "$0")/.."
eval "$(sed -n '/^find_known_commit() {/,/^}/p' git-deployer/root/run.sh)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
WORK_DIR="$TMP/depot"; KNOWN_DEPTH=200
git init -q "$WORK_DIR"
for i in $(seq 1 200); do
  printf 'commit refs/heads/main\ncommitter t <t@t> %d +0000\ndata 1\nx\nM 100644 inline config/a.yaml\ndata <<FIN\nversion %d\nFIN\n\n' "$((1700000000 + i))" "$i"
done | git -C "$WORK_DIR" fast-import --quiet
echo "version 199" > "$TMP/connu"; echo "édité à la main" > "$TMP/inconnu"
attendu="$(git -C "$WORK_DIR" rev-parse main~1)"
for _ in 1 2 3 4 5; do
  code=0; vu="$(find_known_commit main config/a.yaml "$TMP/connu")" || code=$?
  [ "$code" = 0 ] && [ "$vu" = "$attendu" ] || { echo "KO : version connue non reconnue (code $code)"; exit 1; }
done
vu="$(find_known_commit main config/a.yaml "$TMP/inconnu" || true)"
[ -z "$vu" ] || { echo "KO : une édition humaine passe pour une version connue"; exit 1; }
echo "OK : version connue reconnue, édition humaine protégée"
