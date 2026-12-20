#!/usr/bin/env bash
# Verifica con cosign (llave pública cosign/cosign.pub) la firma de las 8 imágenes de
# EntradasYa ANTES de usarlas. Si una sola falla, sale con error.
#
#   ./scripts/verificar-firmas.sh                 verifica las 8 imágenes
#   ./scripts/verificar-firmas.sh --guardar F     además escribe en F el digest verificado
#                                                 de cada una (lo usa levantar.sh)
#   ./scripts/verificar-firmas.sh --demo-fallo    muestra cómo falla: imagen sin firma y
#                                                 llave equivocada
#
# Usa cosign desde su imagen oficial: no hace falta instalarlo.
set -euo pipefail
export MSYS_NO_PATHCONV=1          # Git Bash en Windows: no convertir rutas /x/y
cd "$(dirname "$0")/.."

COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.6"
host_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
COSIGN_DIR="$(host_path "$PWD/cosign")"
cosign() { docker run --rm -v "$COSIGN_DIR:/cosign:ro" "$COSIGN_IMAGE" "$@"; }

if [ "${1:-}" = "--demo-fallo" ]; then
  # Imagen de payments publicada ANTES de activar la firma en el pipeline (commit 067401e).
  SIN_FIRMA="ghcr.io/jalter-ego/entradasya-payments:067401e0334d8dac7354d11158b67d6ba8ab9db5"
  FIRMADA="ghcr.io/jalter-ego/entradasya-payments:develop"

  echo "=== 1. Imagen SIN firma: $SIN_FIRMA"
  if cosign verify --key /cosign/cosign.pub "$SIN_FIRMA" >/dev/null; then
    echo "!! inesperado: la verificación pasó"; exit 1
  fi
  echo "→ RECHAZADA: no se debe desplegar"
  echo

  echo "=== 2. Imagen firmada, pero verificada con OTRA llave (firma que no es nuestra)"
  TMP="$(mktemp -d)"
  docker run --rm -e COSIGN_PASSWORD=demo -v "$(host_path "$TMP"):/k" -w /k "$COSIGN_IMAGE" \
    generate-key-pair >/dev/null 2>&1
  if docker run --rm -v "$(host_path "$TMP"):/k:ro" "$COSIGN_IMAGE" \
       verify --key /k/cosign.pub "$FIRMADA" >/dev/null; then
    rm -rf "$TMP"; echo "!! inesperado: la verificación pasó"; exit 1
  fi
  rm -rf "$TMP"
  echo "→ RECHAZADA: la firma no corresponde a nuestra llave"
  exit 0
fi

OUT=""
if [ "${1:-}" = "--guardar" ]; then OUT="${2:?Falta el archivo de salida}"; fi

# Las 8 imágenes propias, tal como las resuelve el compose (respeta overrides del .env).
mapfile -t IMAGES < <(docker compose config --images | grep '/entradasya-' | sort -u)
[ "${#IMAGES[@]}" -eq 8 ] || { echo "Se esperaban 8 imágenes y hay ${#IMAGES[@]}"; exit 1; }

FAILED=0
VERIFIED=""
for img in "${IMAGES[@]}"; do
  if json="$(cosign verify --key /cosign/cosign.pub "$img" --output json 2>/tmp/cosign-err)"; then
    digest="$(printf '%s' "$json" | grep -o '"docker-manifest-digest":"sha256:[0-9a-f]*"' | head -1 | cut -d'"' -f4)"
    echo "✓ firma válida   $img  ($digest)"
    repo="${img%@*}"                                     # sin @digest
    last="${repo##*/}"
    [[ "$last" == *:* ]] && repo="${repo%:*}"            # sin :tag (respeta host:puerto)
    name="${repo##*/}"                                   # entradasya-auth
    var="$(echo "${name#entradasya-}" | tr '[:lower:]' '[:upper:]')_IMAGE"
    VERIFIED+="$var=$repo@$digest"$'\n'
  else
    echo "✗ SIN FIRMA VÁLIDA  $img"
    sed 's/^/    /' /tmp/cosign-err | tail -2
    FAILED=1
  fi
done

if [ "$FAILED" -ne 0 ]; then
  echo
  echo "Verificación FALLIDA: no se despliega ninguna imagen sin firma válida."
  exit 1
fi

if [ -n "$OUT" ]; then
  printf '# Digests verificados con cosign (generado por verificar-firmas.sh)\n%s' "$VERIFIED" > "$OUT"
fi
echo
echo "Las 8 imágenes tienen firma válida."
