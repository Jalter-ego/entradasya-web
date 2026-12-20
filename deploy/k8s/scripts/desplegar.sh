#!/usr/bin/env bash
# Despliega EntradasYa en el clúster al que apunta kubectl (P1 · A3).
#
# Orden (cada etapa espera a que la anterior esté sana):
#   1. Cosign: verifica la firma de las 8 imágenes (deploy/scripts/verificar-firmas.sh)
#   2. namespace → Secrets (crear-secrets.sh, si faltan) → ConfigMap
#   3. postgres (StatefulSet) → espera rollout
#   4. migraciones (ConfigMaps + Job) → espera complete
#   5. backends: auth, events, tickets, payments, notification, orders, checkin
#   6. web (ConfigMap de Nginx + Deployment + Service LoadBalancer)
#   7. NetworkPolicies y HPA (si existen)
#   8. Espera la URL del LoadBalancer y la pone en PUBLIC_WEB_URL (correo de notification)
#
# Cada Deployment queda fijado al DIGEST que verificó Cosign (no al tag), igual que
# levantar.sh en Docker Compose.
#
# Uso:  ./deploy/k8s/scripts/desplegar.sh [opciones]
#   --parcial          no falla si falta algún manifiesto (útil mientras se integran los PRs)
#   --sin-smtp         crea los Secrets sin smtp-credentials (notification no arranca)
#   --sin-verificar    salta Cosign (solo para pruebas locales; NO en la entrega)
set -euo pipefail

NS="${NAMESPACE:-entradasya}"
K8S="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOY="$(cd "$K8S/.." && pwd)"
PARCIAL=false; SIN_SMTP=""; VERIFICAR=true

for arg in "$@"; do
  case "$arg" in
    --parcial) PARCIAL=true ;;
    --sin-smtp) SIN_SMTP="--sin-smtp" ;;
    --sin-verificar) VERIFICAR=false ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "✗ Opción desconocida: $arg" >&2; exit 1 ;;
  esac
done

paso() { echo; echo "== $*"; }
k() { kubectl -n "$NS" "$@"; }

# Aplica un manifiesto; si falta, falla (o avisa con --parcial). Devuelve 1 si no existía.
aplicar() {
  local f="$K8S/$1"
  if [ ! -f "$f" ]; then
    if $PARCIAL; then echo "· falta $1 (se omite por --parcial)"; return 1; fi
    echo "✗ Falta $1. Usa --parcial para desplegar sin él." >&2; exit 1
  fi
  kubectl apply -f "$f"
}

# Fija el contenedor <svc> del Deployment <svc> al digest verificado por Cosign.
fijar_digest() {
  local svc="$1" var ref
  [ -f "$DIGESTS" ] || return 0
  var="$(echo "$svc" | tr '[:lower:]' '[:upper:]')_IMAGE"
  ref="$(grep -E "^$var=" "$DIGESTS" | cut -d= -f2- || true)"
  [ -n "$ref" ] || return 0
  if k get deploy "$svc" -o jsonpath='{.spec.template.spec.containers[*].name}' | tr ' ' '\n' | grep -qx "$svc"; then
    k set image "deploy/$svc" "$svc=$ref" >/dev/null
    echo "  ↳ $svc fijado a ${ref##*@}"
  else
    echo "  ↳ aviso: deploy/$svc no tiene un contenedor llamado '$svc'; queda con el tag del YAML"
  fi
}

esperar_deploy() { k rollout status "deploy/$1" --timeout=300s; }

# --- 0. Clúster -------------------------------------------------------------------------
command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }
echo "Clúster: $(kubectl config current-context)   Namespace: $NS"

# --- 1. Cosign --------------------------------------------------------------------------
DIGESTS="$DEPLOY/.imagenes-verificadas.env"
paso "1/8 Verificando firmas de las imágenes (Cosign)"
# deploy/.env: contraseñas y llaves locales (las usan verificar-firmas.sh y crear-secrets.sh).
[ -f "$DEPLOY/.env" ] && [ -f "$DEPLOY/keys/auth-private.pem" ] || "$DEPLOY/scripts/generar-env.sh"
if $VERIFICAR; then
  command -v docker >/dev/null && docker info >/dev/null 2>&1 \
    || { echo "✗ Cosign se ejecuta con Docker: abre Docker Desktop (o usa --sin-verificar en pruebas)" >&2; exit 1; }
  "$DEPLOY/scripts/verificar-firmas.sh" --guardar "$DIGESTS" \
    || { echo "Despliegue ABORTADO: hay imágenes sin firma válida." >&2; exit 1; }
else
  echo "⚠ Verificación de firmas OMITIDA (--sin-verificar). No usar en la entrega."
  rm -f "$DIGESTS"
fi

# --- 2. Namespace, Secrets y ConfigMap --------------------------------------------------
paso "2/8 Namespace, Secrets y ConfigMap"
aplicar namespace.yaml
faltan=""
for s in db-passwords internal-tokens jwt-keys; do
  k get secret "$s" >/dev/null 2>&1 || faltan="$faltan $s"
done
[ -n "$SIN_SMTP" ] || k get secret smtp-credentials >/dev/null 2>&1 || faltan="$faltan smtp-credentials"
if [ -n "$faltan" ]; then
  echo "· Faltan Secrets:$faltan → crear-secrets.sh"
  "$K8S/scripts/crear-secrets.sh" $SIN_SMTP
else
  echo "✓ Secrets ya existen (para regenerarlos: scripts/crear-secrets.sh)"
fi
aplicar configmap.yaml

# --- 3. Postgres ------------------------------------------------------------------------
paso "3/8 PostgreSQL (StatefulSet)"
aplicar postgres.yaml
k rollout status statefulset/postgres --timeout=600s

# --- 4. Migraciones ---------------------------------------------------------------------
paso "4/8 Migraciones (Job)"
"$K8S/scripts/cargar-migraciones.sh" --ejecutar

# --- 5. Backends ------------------------------------------------------------------------
paso "5/8 Microservicios"
# Primero los que no dependen de otros backends; orders y checkin al final.
DESPLEGADOS=()
for svc in auth events tickets payments notification orders checkin; do
  if aplicar "$svc.yaml"; then fijar_digest "$svc"; DESPLEGADOS+=("$svc"); fi
done
for svc in "${DESPLEGADOS[@]}"; do esperar_deploy "$svc"; done

# --- 6. Web -----------------------------------------------------------------------------
paso "6/8 Web (puerta de entrada pública)"
HAY_WEB=false
aplicar nginx-k8s-configmap.yaml || true
if aplicar web.yaml; then fijar_digest web; esperar_deploy web; HAY_WEB=true; fi

# --- 7. Extras --------------------------------------------------------------------------
paso "7/8 NetworkPolicies y HPA"
[ -f "$K8S/network-policies.yaml" ] && kubectl apply -f "$K8S/network-policies.yaml" || echo "· sin network-policies.yaml"
# P5: el HPA es opcional y necesita métricas de CPU disponibles.
if [ -f "$K8S/hpa-orders.yaml" ]; then
  if k top pods >/dev/null 2>&1; then
    kubectl apply -f "$K8S/hpa-orders.yaml"
  else
    echo "· HPA de orders omitido: Metrics Server aún no entrega métricas"
  fi
else
  echo "· sin hpa-orders.yaml"
fi

# --- 8. URL pública ---------------------------------------------------------------------
paso "8/8 URL pública"
if $HAY_WEB; then
  URL=""
  for _ in $(seq 1 60); do       # el ELB de AWS tarda 1-3 min en tener DNS
    host="$(k get svc web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [ -n "$host" ]; then URL="http://$host"; break; fi
    sleep 5
  done
  if [ -n "$URL" ]; then
    actual="$(k get configmap entradasya-config -o jsonpath='{.data.PUBLIC_WEB_URL}' 2>/dev/null || true)"
    if [ "$actual" != "$URL" ]; then
      k patch configmap entradasya-config --type merge -p "{\"data\":{\"PUBLIC_WEB_URL\":\"$URL\"}}" >/dev/null
      echo "✓ PUBLIC_WEB_URL = $URL"
      k get deploy notification >/dev/null 2>&1 && k rollout restart deploy/notification >/dev/null \
        && esperar_deploy notification
    fi
  else
    echo "⚠ El LoadBalancer todavía no tiene dirección. Revisa: kubectl -n $NS get svc web"
  fi
else
  echo "· web no desplegado todavía"
fi

echo
k get pods,svc,pvc,job
echo
if [ -n "${URL:-}" ]; then
  echo "Listo: $URL   (el DNS del ELB puede tardar 1-2 min más en responder)"
else
  echo "Despliegue terminado."
fi
