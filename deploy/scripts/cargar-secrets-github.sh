#!/usr/bin/env bash
# Carga los 3 secrets de cosign en los 8 repos de EntradasYa.
# Lo ejecuta el DUEÑO de los repos (en repos de cuenta personal solo él puede crear
# secrets), con GitHub CLI autenticado (gh auth login).
#
#   ./cargar-secrets-github.sh <carpeta con cosign.key, cosign.pub y COSIGN_PASSWORD.txt>
set -euo pipefail
DIR="${1:?Indica la carpeta con cosign.key, cosign.pub y COSIGN_PASSWORD.txt}"
OWNER="${OWNER:-Jalter-ego}"
REPOS=(auth checkin events notification orders payments tickets web)

for f in cosign.key cosign.pub COSIGN_PASSWORD.txt; do
  [ -s "$DIR/$f" ] || { echo "Falta $DIR/$f"; exit 1; }
done

for r in "${REPOS[@]}"; do
  repo="$OWNER/entradasya-$r"
  gh secret set COSIGN_PRIVATE_KEY -R "$repo" < "$DIR/cosign.key"
  gh secret set COSIGN_PUBLIC_KEY  -R "$repo" < "$DIR/cosign.pub"
  gh secret set COSIGN_PASSWORD    -R "$repo" < "$DIR/COSIGN_PASSWORD.txt"
  echo "✓ $repo"
done

echo
echo "Comprobación (deben aparecer los 3 en cada repo):"
for r in "${REPOS[@]}"; do
  printf '%-28s %s\n' "entradasya-$r" "$(gh secret list -R "$OWNER/entradasya-$r" | awk '/^COSIGN_/{print $1}' | tr '\n' ' ')"
done
