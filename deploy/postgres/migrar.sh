#!/bin/sh
# Aplica las migraciones de cada servicio (carpeta migrations/ de cada repo) con el
# usuario exclusivo de su base. Cada archivo de node-pg-migrate tiene una sección
# "-- Up Migration" y otra "-- Down Migration": se ejecuta solo la de subida.
# Las ya aplicadas quedan en la tabla pgmigrations (la misma que usa node-pg-migrate),
# así que volver a ejecutarlo no repite nada.
set -eu

export PGHOST=postgres

for svc in auth events orders payments tickets checkin; do
  db="${svc}_db"
  usr="${svc}_user"
  var="$(echo "$svc" | tr '[:lower:]' '[:upper:]')_DB_PASSWORD"
  PGPASSWORD="$(printenv "$var")"
  export PGPASSWORD

  psql -v ON_ERROR_STOP=1 -q -U "$usr" -d "$db" -c \
    "CREATE TABLE IF NOT EXISTS pgmigrations (id serial PRIMARY KEY, name varchar(255) NOT NULL, run_on timestamp NOT NULL)"

  for file in /migrations/"$svc"/*.sql; do
    [ -e "$file" ] || continue
    name="$(basename "$file" .sql)"
    applied="$(psql -tA -U "$usr" -d "$db" -c "SELECT 1 FROM pgmigrations WHERE name = '$name'")"
    if [ "$applied" = "1" ]; then
      echo "[$svc] ya aplicada: $name"
      continue
    fi
    {
      echo "BEGIN;"
      sed -n '/^-- Up Migration/,/^-- Down Migration/p' "$file" | sed '/^-- Down Migration/d'
      echo ";"
      echo "INSERT INTO pgmigrations (name, run_on) VALUES ('$name', now());"
      echo "COMMIT;"
    } | psql -v ON_ERROR_STOP=1 -q -U "$usr" -d "$db"
    echo "[$svc] aplicada: $name"
  done
done

echo "Migraciones completas."
