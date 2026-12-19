#!/usr/bin/env bash
# Borra EntradasYa del clúster sin dejar recursos de AWS cobrando (P1 · A4).
#
# Orden importante:
#   1. Service web (LoadBalancer): AWS borra el ELB. Si se destruyera el clúster primero,
#      el ELB quedaría huérfano y seguiría cobrando.
#   2. Namespace entradasya: borra pods, PVC y, con ellos, los discos EBS
#      (la StorageClass usa reclaimPolicy: Delete).
#   3. Comprueba que no queden volúmenes (PV) de EntradasYa.
#   4. Con --borrar-cluster, destruye además el clúster EKS (eksctl).
#
# Uso:  ./deploy/k8s/scripts/limpiar.sh [--borrar-cluster] [--si]
#   --borrar-cluster   después de limpiar, ejecuta eksctl delete cluster
#   --si               no pide confirmación
set -euo pipefail
export MSYS_NO_PATHCONV=1

NS="${NAMESPACE:-entradasya}"
K8S="$(cd "$(dirname "$0")/.." && pwd)"
BORRAR_CLUSTER=false; SI=false

for arg in "$@"; do
  case "$arg" in
    --borrar-cluster) BORRAR_CLUSTER=true ;;
    --si) SI=true ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "✗ Opción desconocida: $arg" >&2; exit 1 ;;
  esac
done

command -v kubectl >/dev/null || { echo "✗ Falta kubectl" >&2; exit 1; }
kubectl version --request-timeout=5s >/dev/null 2>&1 \
  || { echo "✗ kubectl no llega al clúster (revisa: kubectl config current-context)" >&2; exit 1; }

CTX="$(kubectl config current-context)"
echo "Clúster: $CTX"
echo "Se borrará el namespace '$NS' con TODOS sus datos (base de datos, portadas y tickets)."
$BORRAR_CLUSTER && echo "Y después se DESTRUIRÁ el clúster EKS completo."
if ! $SI; then
  read -rp "¿Continuar? (escribe si): " r
  [ "$r" = "si" ] || { echo "Cancelado."; exit 1; }
fi

# --- 1. LoadBalancer --------------------------------------------------------------------
echo; echo "== 1/4 Service web (LoadBalancer)"
if kubectl -n "$NS" get svc web >/dev/null 2>&1; then
  kubectl -n "$NS" delete svc web --wait=true --timeout=300s
  echo "✓ Service web borrado (AWS elimina el ELB)"
else
  echo "· no existe svc/web"
fi

# --- 2. Namespace -----------------------------------------------------------------------
echo; echo "== 2/4 Namespace $NS"
if kubectl get namespace "$NS" >/dev/null 2>&1; then
  kubectl delete namespace "$NS" --wait=true --timeout=600s
  echo "✓ Namespace borrado"
else
  echo "· no existe el namespace"
fi

# --- 3. Volúmenes huérfanos -------------------------------------------------------------
echo; echo "== 3/4 Volúmenes (PV) que queden de EntradasYa"
quedan=""
for _ in $(seq 1 24); do       # los discos EBS tardan un poco en liberarse
  quedan="$(kubectl get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace=='$NS')]}{.metadata.name}{' '}{end}" 2>/dev/null || true)"
  [ -z "$quedan" ] && break
  sleep 5
done
if [ -n "$quedan" ]; then
  echo "⚠ Quedan volúmenes: $quedan"
  echo "  Bórralos con: kubectl delete pv $quedan"
  echo "  y revisa en la consola de AWS → EC2 → Volúmenes que no queden discos 'available'."
else
  echo "✓ No quedan volúmenes de EntradasYa"
fi

# --- 4. Clúster -------------------------------------------------------------------------
echo; echo "== 4/4 Clúster EKS"
if $BORRAR_CLUSTER; then
  command -v eksctl >/dev/null || { echo "✗ Falta eksctl" >&2; exit 1; }
  eksctl delete cluster -f "$K8S/infra-eks/cluster-eks.yaml" --wait
  echo
  echo "✓ Clúster destruido. Revisa en la consola de AWS (región del clúster) que no queden:"
  echo "  EC2 → Instancias, Load Balancers y Volúmenes."
else
  echo "· El clúster sigue existiendo (y cobrando). Para destruirlo:"
  echo "  eksctl delete cluster -f deploy/k8s/infra-eks/cluster-eks.yaml"
  echo "  o vuelve a ejecutar este script con --borrar-cluster"
fi
