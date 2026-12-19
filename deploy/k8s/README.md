# EntradasYa en Kubernetes (AWS EKS)

Despliegue de los 8 microservicios, PostgreSQL y las migraciones en Kubernetes, con las
mismas imágenes firmadas (Cosign) que usa Docker Compose. Sin cambios de código.

| Parte | Responsable | Detalle |
|---|---|---|
| Clúster EKS, estructura y scripts de despliegue | P1 | este README |
| PostgreSQL y migraciones | P2 | [README-P2.md](README-P2.md) |
| Secrets, ConfigMap, `auth` y NetworkPolicies | P3 | [README-P3.md](README-P3.md) |

## Requisitos

- `kubectl`, `eksctl` y AWS CLI v2 con credenciales (`aws configure`).
- Docker en marcha: `desplegar.sh` verifica las firmas con Cosign desde su imagen oficial.
- Git Bash en Windows (o cualquier terminal en Linux/macOS).
- Los 8 repos clonados uno al lado del otro (las migraciones se leen de cada repo).

## 1. Crear el clúster (una vez, ~15-20 min)

```bash
aws configure                     # Access Key, Secret Key y región us-east-2
# Si tus credenciales están en un perfil con nombre (aws configure list-profiles):
export AWS_PROFILE=<tu-perfil>    # vale para eksctl, kubectl y aws en esa terminal
aws sts get-caller-identity       # comprueba que las credenciales funcionan

eksctl create cluster -f deploy/k8s/infra-eks/cluster-eks.yaml
kubectl apply -f deploy/k8s/infra-eks/storageclass-gp3.yaml
kubectl get nodes                 # 2 nodos Ready
```

`eksctl` deja `kubectl` apuntando al clúster nuevo. Desde otra PC (con permisos en la
misma cuenta):

```bash
aws eks update-kubeconfig --region us-east-2 --name entradasya
```

La receta crea 2 nodos `c7i-flex.large` (permitidos también en cuentas con plan gratuito), OIDC y el add-on `aws-ebs-csi-driver` con su rol IAM.
`storageclass-gp3.yaml` deja `gp3` como clase por defecto: desde EKS 1.30, `gp2` ya no lo
es y los PVC quedarían en `Pending`.

## 2. Desplegar

```bash
./deploy/k8s/scripts/desplegar.sh
```

1. Verifica con Cosign las 8 imágenes y guarda sus digests.
2. Crea el namespace, los Secrets (si faltan; pide el Gmail de notification) y el ConfigMap.
3. Levanta PostgreSQL y espera a que esté listo.
4. Carga las migraciones y ejecuta el Job.
5. Despliega los backends y **fija cada Deployment al digest verificado**.
6. Despliega web con su Service `LoadBalancer`.
7. Aplica NetworkPolicies y HPA (si existen).
8. Espera la URL del LoadBalancer, la guarda en `PUBLIC_WEB_URL` y reinicia notification.

Opciones: `--parcial` (no falla si falta algún manifiesto, mientras se integran los PRs),
`--sin-smtp` (sin Gmail) y `--sin-verificar` (salta Cosign; solo para pruebas locales).

Se puede volver a ejecutar: no repite migraciones ni pisa los Secrets existentes.

## 3. Verificar

```bash
kubectl -n entradasya get pods,svc,pvc,job
kubectl -n entradasya get svc      # solo web es LoadBalancer con EXTERNAL-IP
```

## 4. Limpiar (al terminar, para no pagar de más)

```bash
./deploy/k8s/scripts/limpiar.sh                    # borra el LoadBalancer y el namespace
./deploy/k8s/scripts/limpiar.sh --borrar-cluster   # además destruye el clúster EKS
```

Primero se borra el Service `web`, para que AWS elimine el ELB; después el namespace, que
borra los PVC y sus discos EBS. Si se destruyera el clúster sin esto, el ELB y los discos
podrían quedar huérfanos y seguir cobrando. Al final, revisar en la consola de AWS
(región `us-east-2`): EC2 → Instancias, Load Balancers y Volúmenes.

**Costo aproximado mientras el clúster existe:** ~0.10 USD/h el control plane + ~0.17 USD/h
los 2 nodos + ~0.025 USD/h el Load Balancer + los discos. EKS no se puede pausar.

## Probar en local (sin AWS)

Con el Kubernetes de Docker Desktop (*Settings → Kubernetes → Enable Kubernetes*):

```bash
kubectl config use-context docker-desktop
./deploy/k8s/scripts/desplegar.sh --parcial --sin-smtp
./deploy/k8s/scripts/limpiar.sh --si
```

No se aplica `storageclass-gp3.yaml`: Docker Desktop ya trae su propia clase por defecto.

## Archivos

| Archivo | Qué es |
|---|---|
| `infra-eks/cluster-eks.yaml` | Receta `eksctl` del clúster (cualquier cuenta AWS) |
| `infra-eks/storageclass-gp3.yaml` | StorageClass `gp3` por defecto para EKS |
| `namespace.yaml` | Namespace `entradasya` |
| `kustomization.yaml` | Índice de recursos (`kubectl kustomize deploy/k8s`) |
| `scripts/desplegar.sh` | Cosign + despliegue en orden + URL pública |
| `scripts/limpiar.sh` | Borra LoadBalancer, namespace y (opcional) el clúster |
| `scripts/crear-secrets.sh` | Los 4 Secrets (P3) |
| `scripts/cargar-migraciones.sh` | ConfigMaps de migraciones y Job (P2) |
