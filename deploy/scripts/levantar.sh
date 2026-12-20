#!/usr/bin/env bash
# Despliegue local con verificación previa:
#   1. verifica con cosign la firma de las 8 imágenes (si una falla, se detiene)
#   2. levanta el compose usando EXACTAMENTE los digests verificados (no el tag, que
#      podría moverse entre la verificación y la descarga)
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || { echo "Falta .env: ejecuta primero ./scripts/generar-env.sh"; exit 1; }

echo "== 1/2 Verificando firmas (cosign)"
if ! ./scripts/verificar-firmas.sh --guardar .imagenes-verificadas.env; then
  echo "Despliegue ABORTADO."
  exit 1
fi

echo
echo "== 2/2 Levantando servicios con las imágenes verificadas"
COMPOSE=(docker compose --env-file .env --env-file .imagenes-verificadas.env)
"${COMPOSE[@]}" pull --quiet
"${COMPOSE[@]}" up -d --no-build --wait
"${COMPOSE[@]}" ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
echo
echo "Listo: http://localhost:8080"
