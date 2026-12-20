#!/usr/bin/env bash
# Carga los datos de demo de EntradasYa en el clúster (P6 · F4).
#
# Equivale a `pnpm run seed` de entradasya-auth y entradasya-events, pero sin la imagen de
# herramientas (las imágenes de producción son distroless y no traen tsx ni los scripts):
#   auth_db    3 cuentas con los IDs reservados de src/users.ts:
#                organizador@demo.bo (organizer) · cliente@demo.bo (customer) ·
#                portero@demo.bo (doorman)
#   events_db  los 7 eventos de demo (6 publicados + 1 borrador) del organizador, con sectores
#
# Cómo:
#   - El hash scrypt de la contraseña se calcula DENTRO del pod de auth (mismo node y mismos
#     parámetros con que auth la verifica). La contraseña viaja por stdin, no por argumentos.
#   - Los INSERT se ejecutan con psql dentro de postgres-0 (superusuario, solo lectura de
#     los Secrets ya montados en ese pod).
#
# Idempotente (mismo criterio que los seeds originales):
#   - Cuentas: ON CONFLICT (id) DO NOTHING -> si ya existen, se CONSERVA su contraseña.
#   - Eventos: actualiza los datos descriptivos; no toca cupos ni precios con reservas.
#
# Contraseña de las 3 cuentas: DEMO_PASSWORD del entorno, o la de deploy/.env; si no hay,
# genera una y la guarda en deploy/.env (fuera de git).
#
# Requisitos: postgres-0 Ready, Job de migraciones completo y Deployment auth Ready.
# Uso:  ./deploy/k8s/scripts/cargar-datos-demo.sh
set -euo pipefail

NS="${NAMESPACE:-entradasya}"
DEPLOY="$(cd "$(dirname "$0")/../.." && pwd)"
ENV_FILE="$DEPLOY/.env"
ORGANIZER_ID=00000000-0000-4000-8000-000000000001

command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }

# Git Bash (Windows) convierte rutas como /nodejs/bin/node en C:/...; aquí son del contenedor.
export MSYS_NO_PATHCONV=1

# --- Requisitos -------------------------------------------------------------------------
kubectl -n "$NS" wait --for=condition=complete job/migraciones --timeout=10s >/dev/null 2>&1 \
  || { echo "✗ job/migraciones no está completo (ver README-P2.md)" >&2; exit 1; }
kubectl -n "$NS" rollout status deploy/auth --timeout=120s >/dev/null \
  || { echo "✗ deploy/auth no está listo (kubectl apply -f deploy/k8s/auth.yaml)" >&2; exit 1; }

# --- Contraseña de demo -----------------------------------------------------------------
if [ -z "${DEMO_PASSWORD:-}" ] && [ -f "$ENV_FILE" ]; then
  DEMO_PASSWORD="$(grep -E '^DEMO_PASSWORD=' "$ENV_FILE" | tail -n1 | cut -d= -f2- | tr -d '\r' || true)"
fi
if [ -z "${DEMO_PASSWORD:-}" ]; then
  DEMO_PASSWORD="Demo-$(openssl rand -hex 6)"
  umask 077
  printf 'DEMO_PASSWORD=%s\n' "$DEMO_PASSWORD" >> "$ENV_FILE"
  echo "· DEMO_PASSWORD generada y guardada en deploy/.env"
fi
# Mismo rango que valida auth (newPassword: 8 a 128 caracteres).
if [ "${#DEMO_PASSWORD}" -lt 8 ] || [ "${#DEMO_PASSWORD}" -gt 128 ]; then
  echo "✗ DEMO_PASSWORD debe tener de 8 a 128 caracteres" >&2; exit 1
fi

# --- Hashes scrypt (uno por cuenta, cada uno con su sal) --------------------------------
# Formato de entradasya-auth/src/password.ts: scrypt$N$r$p$<sal hex>$<hash hex>
HASHES="$(printf '%s' "$DEMO_PASSWORD" | kubectl -n "$NS" exec -i deploy/auth -c auth -- \
  /nodejs/bin/node -e '
    const { randomBytes, scryptSync } = require("node:crypto");
    const p = { N: 32768, r: 8, p: 3, maxmem: 64 * 1024 ** 2 };
    let pw = "";
    process.stdin.on("data", (d) => (pw += d)).on("end", () => {
      for (let i = 0; i < 3; i++) {
        const salt = randomBytes(16);
        const key = scryptSync(pw, salt, 32, p);
        console.log(`scrypt$${p.N}$${p.r}$${p.p}$${salt.toString("hex")}$${key.toString("hex")}`);
      }
    });')"
HASHES="$(printf '%s' "$HASHES" | tr -d '\r')"
mapfile -t H <<< "$HASHES"
for h in "${H[@]}"; do
  [[ "$h" =~ ^scrypt\$32768\$8\$3\$[0-9a-f]{32}\$[0-9a-f]{64}$ ]] \
    || { echo "✗ auth devolvió un hash inesperado" >&2; exit 1; }
done
[ "${#H[@]}" -eq 3 ] || { echo "✗ se esperaban 3 hashes" >&2; exit 1; }

psql_en() { kubectl -n "$NS" exec -i postgres-0 -c postgres -- psql -U postgres -d "$1" -v ON_ERROR_STOP=1 -q "${@:2}"; }

# --- auth_db: cuentas de demo -----------------------------------------------------------
{
  echo "BEGIN;"
  echo "INSERT INTO users (id, name, email, role, password_hash) VALUES"
  echo "  ('00000000-0000-4000-8000-000000000001', 'Organizador de demo', 'organizador@demo.bo', 'organizer', '${H[0]}'),"
  echo "  ('00000000-0000-4000-8000-000000000002', 'Cliente de demo',     'cliente@demo.bo',     'customer',  '${H[1]}'),"
  echo "  ('00000000-0000-4000-8000-000000000003', 'Portero de demo',     'portero@demo.bo',     'doorman',   '${H[2]}')"
  echo "ON CONFLICT (id) DO NOTHING;"
  cat <<'SQL'
-- Igual que el seed original: un ID reservado no puede pertenecer a otra cuenta.
DO $$
BEGIN
  IF (SELECT count(*) FROM users WHERE (id::text, email, role) IN (
        ('00000000-0000-4000-8000-000000000001', 'organizador@demo.bo', 'organizer'),
        ('00000000-0000-4000-8000-000000000002', 'cliente@demo.bo',     'customer'),
        ('00000000-0000-4000-8000-000000000003', 'portero@demo.bo',     'doorman'))) <> 3 THEN
    RAISE EXCEPTION 'Un ID reservado de demo pertenece a otra cuenta.';
  END IF;
END $$;
COMMIT;
SQL
} | psql_en auth_db
echo "✓ auth_db: 3 cuentas de demo (las existentes conservan su contraseña)"

# --- events_db: eventos y sectores de demo ----------------------------------------------
CURRENCY="$(kubectl -n "$NS" get configmap entradasya-config -o jsonpath='{.data.CURRENCY}' 2>/dev/null || true)"
CURRENCY="$(printf '%s' "${CURRENCY:-BOB}" | tr '[:lower:]' '[:upper:]')"
[[ "$CURRENCY" =~ ^[A-Z]{3}$ ]] || { echo "✗ CURRENCY inválida: $CURRENCY" >&2; exit 1; }

psql_en events_db -v organizer="$ORGANIZER_ID" -v currency="$CURRENCY" <<'SQL'
BEGIN;

-- dias/hora: fecha dentro de N días a la hora local de Bolivia (UTC-4), como inDays() del seed.
CREATE TEMP TABLE demo_events (
  id uuid, title text, description text, venue text, city text, category text,
  dias int, hora int, minuto int, image_url text, status text
) ON COMMIT DROP;
INSERT INTO demo_events VALUES
  ('10000000-0000-4000-8000-000000000001', 'Noche de Rock Nacional',
   E'Las bandas más queridas del rock boliviano en una sola noche.\n\nApertura de puertas 18:30.',
   'Teatro al Aire Libre', 'La Paz', 'concierto', 30, 20, 0,
   'https://picsum.photos/seed/rock-nacional/900/1100', 'published'),
  ('10000000-0000-4000-8000-000000000002', 'Festival de Jazz',
   'Tres escenarios y artistas invitados de todo el continente.',
   'Teatro Municipal', 'Cochabamba', 'festival', 45, 19, 30,
   'https://picsum.photos/seed/jazz-fest/900/1100', 'published'),
  ('10000000-0000-4000-8000-000000000003', 'Stand-up (borrador)',
   'Todavía sin publicar.',
   'Centro Cultural', 'Sucre', 'teatro', 60, 20, 0,
   NULL, 'draft'),
  ('10000000-0000-4000-8000-000000000004', 'Sunset Electrónico',
   'DJs nacionales e internacionales desde el atardecer hasta la madrugada.',
   'Arena Santa Cruz', 'Santa Cruz de la Sierra', 'electronica', 5, 17, 0,
   'https://picsum.photos/seed/sunset-electro/900/1100', 'published'),
  ('10000000-0000-4000-8000-000000000005', 'Hilos de tango',
   'Gala de fin de año con orquesta en vivo y parejas de baile invitadas.',
   'Teatro Doña Albina', 'La Paz', 'teatro', 12, 19, 0,
   'https://picsum.photos/seed/tango-gala/900/1100', 'published'),
  ('10000000-0000-4000-8000-000000000006', 'Clásico del Valle',
   'El partido más esperado de la temporada.',
   'Estadio Félix Capriles', 'Cochabamba', 'deportes', 20, 16, 0,
   'https://picsum.photos/seed/clasico-valle/900/1100', 'published'),
  ('10000000-0000-4000-8000-000000000007', 'Taller de producción musical',
   'Jornada práctica de grabación, mezcla y masterización. Cupos limitados.',
   'Casa de la Cultura', 'Tarija', 'capacitacion', 9, 9, 0,
   'https://picsum.photos/seed/taller-produccion/900/1100', 'published');

CREATE TEMP TABLE demo_sectors (
  id uuid, event_id uuid, name text, price_minor int, capacity int
) ON COMMIT DROP;
INSERT INTO demo_sectors VALUES
  ('11000000-0000-4000-8000-000000000101', '10000000-0000-4000-8000-000000000001', 'General',      12000,  200),
  ('11000000-0000-4000-8000-000000000102', '10000000-0000-4000-8000-000000000001', 'VIP',          29000,   80),
  ('11000000-0000-4000-8000-000000000103', '10000000-0000-4000-8000-000000000001', 'Fosa',         49000,    2),
  ('11000000-0000-4000-8000-000000000201', '10000000-0000-4000-8000-000000000002', 'General',       6500,  120),
  ('11000000-0000-4000-8000-000000000301', '10000000-0000-4000-8000-000000000003', 'Sala',          4000,   50),
  ('11000000-0000-4000-8000-000000000401', '10000000-0000-4000-8000-000000000004', 'Pista',        15000,  500),
  ('11000000-0000-4000-8000-000000000402', '10000000-0000-4000-8000-000000000004', 'Backstage',    40000,   40),
  ('11000000-0000-4000-8000-000000000501', '10000000-0000-4000-8000-000000000005', 'Platea',       11000,  150),
  ('11000000-0000-4000-8000-000000000502', '10000000-0000-4000-8000-000000000005', 'Mezzanine',     8000,   60),
  ('11000000-0000-4000-8000-000000000601', '10000000-0000-4000-8000-000000000006', 'Curva',         3500, 1000),
  ('11000000-0000-4000-8000-000000000602', '10000000-0000-4000-8000-000000000006', 'Preferencia',   9000,  400),
  ('11000000-0000-4000-8000-000000000701', '10000000-0000-4000-8000-000000000007', 'Participante', 25000,   25);

INSERT INTO events (id, organizer_id, title, description, venue, city, category, starts_at, image_url, currency, status)
SELECT d.id, :'organizer'::uuid, d.title, d.description, d.venue, d.city, d.category,
       (date_trunc('day', (now() + d.dias * interval '1 day') AT TIME ZONE 'UTC')
         + make_interval(hours => d.hora + 4, mins => d.minuto)) AT TIME ZONE 'UTC',
       d.image_url, :'currency', d.status
FROM demo_events d
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title, description = EXCLUDED.description, venue = EXCLUDED.venue,
  city = EXCLUDED.city, category = EXCLUDED.category, starts_at = EXCLUDED.starts_at,
  image_url = EXCLUDED.image_url,
  -- Con reservas, la moneda queda fija para no mezclarla con la de las reservas.
  currency = CASE WHEN EXISTS (SELECT 1 FROM reservations r WHERE r.event_id = events.id)
                  THEN events.currency ELSE EXCLUDED.currency END,
  updated_at = now();

-- Quita sectores de demo que ya no están en la lista (solo si nunca tuvieron reservas).
DELETE FROM sectors s
WHERE s.event_id IN (SELECT id FROM demo_events)
  AND s.id NOT IN (SELECT id FROM demo_sectors)
  AND NOT EXISTS (SELECT 1 FROM reservations r WHERE r.sector_id = s.id);

-- Un sector viejo con reservas que ocupa el mismo nombre se conserva y se omite el nuevo
-- (si no, UNIQUE(event_id, name) abortaría toda la carga).
DO $$
DECLARE d record;
BEGIN
  FOR d IN SELECT ds.name, ds.event_id FROM demo_sectors ds
           WHERE EXISTS (SELECT 1 FROM sectors x
                         WHERE x.event_id = ds.event_id AND x.name = ds.name AND x.id <> ds.id)
  LOOP
    RAISE NOTICE 'se omite el sector "%" del evento %: ya existe otro con reservas', d.name, d.event_id;
  END LOOP;
END $$;

-- La capacidad nunca baja de lo ya reservado. Con reservas, el precio queda fijo.
INSERT INTO sectors (id, event_id, name, price_minor, capacity)
SELECT d.id, d.event_id, d.name, d.price_minor, d.capacity
FROM demo_sectors d
WHERE NOT EXISTS (SELECT 1 FROM sectors x WHERE x.event_id = d.event_id AND x.name = d.name AND x.id <> d.id)
ON CONFLICT (id) DO UPDATE SET
  name = EXCLUDED.name,
  price_minor = CASE WHEN sectors.reserved > 0 OR EXISTS (SELECT 1 FROM reservations r WHERE r.sector_id = sectors.id)
                     THEN sectors.price_minor ELSE EXCLUDED.price_minor END,
  capacity = GREATEST(EXCLUDED.capacity, sectors.reserved),
  updated_at = now();

COMMIT;
SQL
echo "✓ events_db: 7 eventos de demo del organizador $ORGANIZER_ID ($CURRENCY)"

echo
echo "Cuentas: organizador@demo.bo · cliente@demo.bo · portero@demo.bo"
echo "Contraseña: DEMO_PASSWORD de deploy/.env  (grep DEMO_PASSWORD deploy/.env)"
