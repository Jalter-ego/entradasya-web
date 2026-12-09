#!/bin/sh
# Se ejecuta UNA vez, cuando Postgres arranca con el volumen vacío
# (docker-entrypoint-initdb.d). Crea las 6 bases y sus usuarios exclusivos con
# create-databases.sql; las claves llegan por variables de entorno (.env).
set -eu

psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres -f /sql/create-databases.sql \
  -v auth_password="$AUTH_DB_PASSWORD" \
  -v events_password="$EVENTS_DB_PASSWORD" \
  -v orders_password="$ORDERS_DB_PASSWORD" \
  -v payments_password="$PAYMENTS_DB_PASSWORD" \
  -v tickets_password="$TICKETS_DB_PASSWORD" \
  -v checkin_password="$CHECKIN_DB_PASSWORD"
