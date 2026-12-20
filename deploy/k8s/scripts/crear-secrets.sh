#!/usr/bin/env bash
# Crea (o actualiza) en Kubernetes los 4 Secrets de EntradasYa (P3 · C2):
#   db-passwords, internal-tokens, jwt-keys, smtp-credentials
#
# Reutiliza los secretos locales de Docker Compose (fuera de git):
#   deploy/.env    contraseñas de Postgres y tokens internos
#   deploy/keys/   par RSA de JWT
# Si no existen, los genera con deploy/scripts/generar-env.sh.
#
# Gmail (solo notification): toma SMTP_USER, SMTP_PASSWORD y MAIL_FROM del entorno o los
# pide por teclado (la contraseña sin eco). Con --sin-smtp no crea smtp-credentials
# (notification no arrancará hasta que exista).
#
# Idempotente: se puede ejecutar de nuevo (create --dry-run | apply).
# Los valores nunca pasan por la línea de comandos (no quedan en el historial ni en ps):
# se escriben a archivos temporales con permisos 600 que se borran al salir.
#
# Uso:  ./deploy/k8s/scripts/crear-secrets.sh [--sin-smtp]
set -euo pipefail

NS="${NAMESPACE:-entradasya}"
SIN_SMTP=false
[ "${1:-}" = "--sin-smtp" ] && SIN_SMTP=true

DEPLOY="$(cd "$(dirname "$0")/../.." && pwd)"
ENV_FILE="$DEPLOY/.env"
KEYS="$DEPLOY/keys"

command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }

if [ ! -f "$ENV_FILE" ] || [ ! -f "$KEYS/auth-private.pem" ]; then
  echo "· Faltan deploy/.env o deploy/keys: generándolos"
  "$DEPLOY/scripts/generar-env.sh"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
umask 077

# Valor de una variable de deploy/.env sin ejecutar el archivo.
valor() {
  local v
  v="$(grep -E "^$1=" "$ENV_FILE" | tail -n1 | cut -d= -f2- | tr -d '\r')"
  [ -n "$v" ] || { echo "✗ $1 vacío o ausente en deploy/.env" >&2; exit 1; }
  printf '%s' "$v"
}

# Escribe un env-file solo con las claves pedidas.
env_file() {
  local out="$1"; shift
  : > "$out"
  for k in "$@"; do printf '%s=%s\n' "$k" "$(valor "$k")" >> "$out"; done
}

aplicar() { kubectl -n "$NS" create secret generic "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

env_file "$TMP/db.env" POSTGRES_PASSWORD AUTH_DB_PASSWORD EVENTS_DB_PASSWORD ORDERS_DB_PASSWORD \
  PAYMENTS_DB_PASSWORD TICKETS_DB_PASSWORD CHECKIN_DB_PASSWORD
aplicar db-passwords --from-env-file="$TMP/db.env"
echo "✓ db-passwords"

env_file "$TMP/tokens.env" TOKEN_ORDERS_EVENTS TOKEN_ORDERS_PAYMENTS TOKEN_ORDERS_TICKETS \
  TOKEN_ORDERS_NOTIFICATIONS TOKEN_CHECKIN_TICKETS
aplicar internal-tokens --from-env-file="$TMP/tokens.env"
echo "✓ internal-tokens"

aplicar jwt-keys \
  --from-file=auth-private.pem="$KEYS/auth-private.pem" \
  --from-file=auth-public.pem="$KEYS/auth-public.pem"
echo "✓ jwt-keys"

if $SIN_SMTP; then
  echo "· smtp-credentials omitido (--sin-smtp): notification no arrancará sin él"
else
  if [ -z "${SMTP_USER:-}" ]; then read -rp "Gmail (SMTP_USER): " SMTP_USER; fi
  if [ -z "${SMTP_PASSWORD:-}" ]; then read -rsp "App Password de Gmail (no se muestra): " SMTP_PASSWORD; echo; fi
  SMTP_PASSWORD="${SMTP_PASSWORD// /}"   # Google la muestra en grupos de 4 con espacios
  MAIL_FROM="${MAIL_FROM:-EntradasYa <$SMTP_USER>}"
  if [ -z "$SMTP_USER" ] || [ -z "$SMTP_PASSWORD" ]; then
    echo "✗ SMTP_USER y SMTP_PASSWORD son obligatorios (o usa --sin-smtp)" >&2; exit 1
  fi
  printf 'SMTP_USER=%s\nSMTP_PASSWORD=%s\nMAIL_FROM=%s\n' "$SMTP_USER" "$SMTP_PASSWORD" "$MAIL_FROM" > "$TMP/smtp.env"
  aplicar smtp-credentials --from-env-file="$TMP/smtp.env"
  echo "✓ smtp-credentials"
fi

for s in db-passwords internal-tokens jwt-keys smtp-credentials; do
  kubectl -n "$NS" label secret "$s" app.kubernetes.io/part-of=entradasya --overwrite >/dev/null 2>&1 || true
done
kubectl -n "$NS" get secrets -l app.kubernetes.io/part-of=entradasya 2>/dev/null || true
