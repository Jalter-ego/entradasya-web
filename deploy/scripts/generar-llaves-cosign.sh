#!/usr/bin/env bash
# Genera el par de llaves de cosign (una sola vez para todo el equipo).
#   ./scripts/generar-llaves-cosign.sh <carpeta-fuera-de-git>
# Crea cosign.key (privada, cifrada con la contraseña), cosign.pub (pública) y
# COSIGN_PASSWORD.txt. La privada y la contraseña NUNCA se suben a git: van a GitHub
# Secrets (scripts/cargar-secrets-github.sh). La pública se copia a cosign/cosign.pub.
set -euo pipefail
export MSYS_NO_PATHCONV=1
DIR="${1:?Indica una carpeta FUERA de los repos}"
mkdir -p "$DIR"
[ -e "$DIR/cosign.key" ] && { echo "Ya existe $DIR/cosign.key"; exit 1; }

host_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
PASSWORD="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-28)"
printf '%s' "$PASSWORD" > "$DIR/COSIGN_PASSWORD.txt"

docker run --rm -e COSIGN_PASSWORD="$PASSWORD" -v "$(host_path "$(cd "$DIR" && pwd)"):/keys" -w /keys \
  ghcr.io/sigstore/cosign/cosign:v3.1.6 generate-key-pair

echo "Listo en $DIR: cosign.key, cosign.pub, COSIGN_PASSWORD.txt"
