#!/usr/bin/env bash
# Verifica la superficie de ataque de EntradasYa en el clúster (P6 · F5).
#
# Regla del proyecto: SOLO web se expone a Internet (Service LoadBalancer 80 -> 8080); todo
# lo demás (7 backends + postgres) es ClusterIP, sin IP pública. Falla (exit 1) si:
#   - algún Service distinto de web no es ClusterIP (NodePort / LoadBalancer / ExternalName)
#     o tiene externalIPs
#   - web no es LoadBalancer, no publica el puerto 80 -> 8080, o hay más de un Service público
#   - existe un Ingress en el namespace (otra puerta pública no prevista)
#   - algún pod usa hostNetwork o hostPort (saltaría al nodo sin pasar por un Service)
# Además muestra la URL pública del LoadBalancer (DNS del ELB en EKS, localhost en Docker
# Desktop) o avisa si aún está <pending>.
#
# Uso:  ./deploy/k8s/scripts/verificar-superficie.sh
set -euo pipefail

NS="${NAMESPACE:-entradasya}"

command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }

FALLAS=0
falla() { echo "✗ $*"; FALLAS=$((FALLAS + 1)); }

echo "Services en el namespace $NS:"
kubectl -n "$NS" get svc -o wide
echo

# nombre|tipo|externalIPs|puertos (port:targetPort)|ingress del LB (ip o hostname)
SVCS="$(kubectl -n "$NS" get svc -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.type}|{.spec.externalIPs}|{range .spec.ports[*]}{.port}:{.targetPort},{end}|{range .status.loadBalancer.ingress[*]}{.hostname}{.ip} {end}{"\n"}{end}')"
[ -n "$SVCS" ] || { echo "✗ No hay Services en $NS (¿se desplegó?)" >&2; exit 1; }

PUBLICOS=0
URL=""
while IFS='|' read -r nombre tipo extips puertos lb; do
  [ -n "$nombre" ] || continue
  [ -z "$extips" ] || falla "$nombre tiene externalIPs: $extips"
  if [ "$tipo" != ClusterIP ]; then PUBLICOS=$((PUBLICOS + 1)); fi
  if [ "$nombre" = web ]; then
    if [ "$tipo" != LoadBalancer ]; then
      falla "web es $tipo; debe ser LoadBalancer"
    elif [[ ",$puertos" != *",80:http,"* && ",$puertos" != *",80:8080,"* ]]; then
      falla "web no publica 80 -> 8080 (puertos: ${puertos%,})"
    else
      echo "✓ web: LoadBalancer 80 -> 8080 (única puerta pública)"
      lb="${lb%% *}"
      [ -n "$lb" ] && URL="http://$lb" || echo "· web: EXTERNAL-IP aún <pending> (en EKS el ELB tarda 1-3 min)"
    fi
  elif [ "$tipo" = ClusterIP ]; then
    echo "✓ $nombre: ClusterIP (solo dentro del clúster)"
  else
    falla "$nombre es $tipo: expone un backend fuera del clúster"
  fi
done <<< "$SVCS"

grep -q '^web|' <<< "$SVCS" || falla "no existe el Service web"
[ "$PUBLICOS" -le 1 ] || falla "hay $PUBLICOS Services no-ClusterIP; solo web debe serlo"

INGRESS="$(kubectl -n "$NS" get ingress -o name 2>/dev/null || true)"
[ -z "$INGRESS" ] && echo "✓ sin Ingress en $NS" || falla "Ingress no previsto: $INGRESS"

HOSTNET="$(kubectl -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.hostNetwork}|{.spec.containers[*].ports[*].hostPort}{"\n"}{end}' \
  | awk -F'|' '$2 == "true" || $3 != "" { print $1 }')"
[ -z "$HOSTNET" ] && echo "✓ ningún pod usa hostNetwork ni hostPort" \
  || falla "pods con hostNetwork/hostPort: $(echo "$HOSTNET" | tr '\n' ' ')"

echo
if [ "$FALLAS" -gt 0 ]; then
  echo "✗ Superficie de ataque NO cumple: $FALLAS problema(s)"
  exit 1
fi
echo "✓ Superficie mínima: solo web es público${URL:+ · URL pública: $URL}"
