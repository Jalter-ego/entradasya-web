#!/usr/bin/env bash
# Prepara lo que el compose necesita y NO se sube a git:
#   - .env          claves de Postgres y tokens internos entre servicios (aleatorios)
#   - keys/         par RSA con el que auth firma los JWT (los demás validan con la pública)
# No pisa nada que ya exista. Requiere openssl (viene con Git Bash).
set -euo pipefail
cd "$(dirname "$0")/.."

rnd() { openssl rand -hex 24; }

if [ -f .env ]; then
  echo "· .env ya existe, no se modifica"
else
  cat > .env <<EOF
# Generado por scripts/generar-env.sh. NO subir a git.
POSTGRES_PASSWORD=$(rnd)
AUTH_DB_PASSWORD=$(rnd)
EVENTS_DB_PASSWORD=$(rnd)
ORDERS_DB_PASSWORD=$(rnd)
PAYMENTS_DB_PASSWORD=$(rnd)
TICKETS_DB_PASSWORD=$(rnd)
CHECKIN_DB_PASSWORD=$(rnd)

TOKEN_ORDERS_EVENTS=$(rnd)
TOKEN_ORDERS_PAYMENTS=$(rnd)
TOKEN_ORDERS_TICKETS=$(rnd)
TOKEN_ORDERS_NOTIFICATIONS=$(rnd)
TOKEN_CHECKIN_TICKETS=$(rnd)
EOF
  echo "✓ .env generado"
fi

mkdir -p keys
if [ -f keys/auth-private.pem ]; then
  echo "· keys/auth-private.pem ya existe, no se modifica"
else
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out keys/auth-private.pem 2>/dev/null
  openssl pkey -in keys/auth-private.pem -pubout -out keys/auth-public.pem
  # Los contenedores corren como usuario sin privilegios (nonroot): deben poder leerla.
  chmod 644 keys/auth-private.pem keys/auth-public.pem
  echo "✓ par RSA de JWT generado en keys/"
fi
