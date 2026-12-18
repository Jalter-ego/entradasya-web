#!/usr/bin/env bash
# Crea (o actualiza) en Kubernetes los ConfigMaps que necesita el Job `migraciones` (P2 · B4):
#   - migrations-script      desde deploy/postgres/migrar.sh
#   - migrations-auth        desde <repos>/entradasya-auth/migrations  o <repos>/auth/migrations
#   - migrations-events      desde <repos>/entradasya-events/migrations o <repos>/events/migrations
#   - migrations-orders      desde <repos>/entradasya-orders/migrations o <repos>/orders/migrations
#   - migrations-payments    desde <repos>/entradasya-payments/migrations o <repos>/payments/migrations
#   - migrations-tickets     desde <repos>/entradasya-tickets/migrations o <repos>/tickets/migrations
#   - migrations-checkin     desde <repos>/entradasya-checkin/migrations o <repos>/checkin/migrations
#
# Idempotente: usa `create configmap --dry-run=client -o yaml | kubectl apply -f -`.
#
# Uso:
#   ./deploy/k8s/scripts/cargar-migraciones.sh [--repos-dir <ruta>] [--ejecutar]
#
# Variables opcionales:
#   NAMESPACE   namespace destino (por defecto: entradasya)
#   REPOS_DIR   carpeta padre donde viven los 6 repos hermanos (por defecto: carpeta padre de web)
set -euo pipefail

NS="${NAMESPACE:-entradasya}"
DEPLOY="$(cd "$(dirname "$0")/../.." && pwd)"
DEFAULT_REPOS_DIR="$(cd "$DEPLOY/../.." && pwd)"
REPOS_DIR="${REPOS_DIR:-$DEFAULT_REPOS_DIR}"
EJECUTAR=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repos-dir)
      REPOS_DIR="${2:?Falta la ruta para --repos-dir}"
      shift 2
      ;;
    --ejecutar)
      EJECUTAR=true
      shift
      ;;
    -h|--help)
      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "✗ Opción desconocida: $1" >&2
      exit 1
      ;;
  esac
done

command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }

MIGRAR_SH="$DEPLOY/postgres/migrar.sh"
[ -f "$MIGRAR_SH" ] || { echo "✗ No se encontró $MIGRAR_SH" >&2; exit 1; }

aplicar_cm() {
  local name="$1"; shift
  kubectl -n "$NS" create configmap "$name" "$@" --dry-run=client -o yaml \
    | kubectl apply -f - >/dev/null
  kubectl -n "$NS" label configmap "$name" \
    app=migraciones app.kubernetes.io/part-of=entradasya --overwrite >/dev/null
}

buscar_migraciones() {
  local svc="$1"
  local candidato
  for candidato in "$REPOS_DIR/entradasya-$svc/migrations" "$REPOS_DIR/$svc/migrations"; do
    if [ -d "$candidato" ]; then
      printf '%s' "$candidato"
      return 0
    fi
  done
  return 1
}

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

aplicar_cm migrations-script --from-file=migrar.sh="$MIGRAR_SH"
echo "✓ migrations-script ($MIGRAR_SH)"

SERVICIOS=(auth events orders payments tickets checkin)
for svc in "${SERVICIOS[@]}"; do
  dir="$(buscar_migraciones "$svc" || true)"
  if [ -z "$dir" ]; then
    echo "✗ No se encontró la carpeta migrations/ de '$svc' en $REPOS_DIR" >&2
    echo "  Probé: $REPOS_DIR/entradasya-$svc/migrations y $REPOS_DIR/$svc/migrations" >&2
    echo "  Indica la ruta con: $0 --repos-dir <carpeta-con-los-repos>" >&2
    exit 1
  fi

  args=()
  for sql in "$dir"/*.sql; do
    [ -e "$sql" ] || continue
    args+=(--from-file="$sql")
  done
  if [ "${#args[@]}" -eq 0 ]; then
    echo "✗ No hay archivos .sql en $dir" >&2
    exit 1
  fi

  aplicar_cm "migrations-$svc" "${args[@]}"
  echo "✓ migrations-$svc (${#args[@]} archivo(s) desde $dir)"
done

kubectl -n "$NS" get configmaps -l app=migraciones

if $EJECUTAR; then
  echo
  echo "· Re-ejecutando Job migraciones..."
  kubectl -n "$NS" delete job migraciones --ignore-not-found >/dev/null
  kubectl apply -f "$DEPLOY/k8s/migraciones-job.yaml"
  kubectl -n "$NS" wait --for=condition=complete job/migraciones --timeout=180s
  kubectl -n "$NS" logs job/migraciones -c migraciones
fi
