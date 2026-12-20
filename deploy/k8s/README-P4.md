# P4 · Microservicios con almacenamiento persistente (`events` + `tickets`)

| Archivo | Tarea | Qué es |
|---|---|---|
| `events.yaml` | D1, D3 | PVC `events-covers` (`1Gi`, RWO) + Deployment (`replicas: 1`, `Recreate`) + Service ClusterIP `events:3002` |
| `tickets.yaml` | D2, D3 | PVC `tickets-data` (`1Gi`, RWO) + Deployment (`replicas: 1`, `Recreate`) + Service ClusterIP `tickets:3005` |
| `kustomization.yaml` | A2 / P4 | Se habilitan `events.yaml` y `tickets.yaml` en el índice de Kustomize |

## Decisiones técnicas

- **Almacenamiento portable (`ReadWriteOnce`):** los PVCs `events-covers` y `tickets-data` no fijan `storageClassName`, de modo que usan `gp3` en AWS EKS y la clase por defecto en local (`kind` / Docker Desktop / `minikube`).
- **`replicas: 1` y `strategy: Recreate`:** ambos servicios escriben archivos en disco (`EVENTS_STORAGE_DIR=/app/data/event-covers` y `TICKETS_STORAGE_DIR=/app/data/tickets`). Con `Recreate` se evita el error `Multi-Attach` de EBS al reiniciar o actualizar el pod.
- **Hardening distroless + EBS (D3):**
  - Pod: `runAsNonRoot: true`, `runAsUser: 65532`, `runAsGroup: 65532`, `fsGroup: 65532`, `fsGroupChangePolicy: OnRootMismatch`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`, `enableServiceLinks: false`.
  - Contenedor: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `emptyDir` en `/tmp`.
  - Secrets de mínimo privilegio: cada servicio referencia únicamente sus propias keys con `secretKeyRef` y `configMapKeyRef`, y monta **solo** `auth-public.pem` del Secret `jwt-keys` (`defaultMode: 0440`).
- **Probes:** `startupProbe` y `readinessProbe` consultan `GET /health`; `livenessProbe` usa `tcpSocket` para que una caída temporal de Postgres retire el pod del Service sin provocar reinicios en bucle.
- **Integración con `desplegar.sh` y `network-policies.yaml`:** los contenedores se llaman `events` y `tickets` (para que `fijar_digest` fije el digest verificado con Cosign) y los pods llevan las etiquetas `app: events` y `app: tickets`.

## Variables y Secrets usados

| Servicio | ConfigMap (`entradasya-config`) | Secret `db-passwords` | Secret `internal-tokens` | Secret `jwt-keys` |
|---|---|---|---|---|
| `events` | `CURRENCY`, `DATABASE_SSL`, `JWT_ALG`, `JWT_ISSUER`, `JWT_AUDIENCE` | `EVENTS_DB_PASSWORD` | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_EVENTS` | `auth-public.pem` |
| `tickets` | `DISPLAY_TIME_ZONE`, `DATABASE_SSL`, `JWT_ALG`, `JWT_ISSUER`, `JWT_AUDIENCE` | `TICKETS_DB_PASSWORD` | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_TICKETS`, `INTERNAL_TOKEN_CHECKIN` ← `TOKEN_CHECKIN_TICKETS` | `auth-public.pem` |

## Despliegue individual

```bash
kubectl apply -f deploy/k8s/events.yaml -f deploy/k8s/tickets.yaml
kubectl -n entradasya rollout status deploy/events
kubectl -n entradasya rollout status deploy/tickets
```

## Pruebas de aceptación (D4)

```bash
# 1) Pods Running 1/1, Services ClusterIP y PVCs Bound
kubectl -n entradasya get deploy,svc,pvc,pods -l 'app in (events,tickets)'

# 2) Verificar usuario nonroot (65532), raíz solo lectura y solo llave pública montada
kubectl -n entradasya exec deploy/events -- /nodejs/bin/node -e \
  "console.log({uid: process.getuid(), jwt: require('fs').readdirSync('/run/secrets/jwt')})"
kubectl -n entradasya exec deploy/tickets -- /nodejs/bin/node -e \
  "console.log({uid: process.getuid(), jwt: require('fs').readdirSync('/run/secrets/jwt')})"

# 3) Prueba de escritura y persistencia tras reiniciar los pods (sin EACCES)
kubectl -n entradasya exec deploy/events -- /nodejs/bin/node -e \
  "require('fs').writeFileSync('/app/data/event-covers/.p4-test', 'ok')"
kubectl -n entradasya delete pod -l app=events
kubectl -n entradasya rollout status deploy/events
kubectl -n entradasya exec deploy/events -- /nodejs/bin/node -e \
  "console.log(require('fs').readFileSync('/app/data/event-covers/.p4-test', 'utf8'))"
kubectl -n entradasya exec deploy/events -- /nodejs/bin/node -e \
  "require('fs').unlinkSync('/app/data/event-covers/.p4-test')"

kubectl -n entradasya exec deploy/tickets -- /nodejs/bin/node -e \
  "require('fs').writeFileSync('/app/data/tickets/.p4-test', 'ok')"
kubectl -n entradasya delete pod -l app=tickets
kubectl -n entradasya rollout status deploy/tickets
kubectl -n entradasya exec deploy/tickets -- /nodejs/bin/node -e \
  "console.log(require('fs').readFileSync('/app/data/tickets/.p4-test', 'utf8'))"
kubectl -n entradasya exec deploy/tickets -- /nodejs/bin/node -e \
  "require('fs').unlinkSync('/app/data/tickets/.p4-test')"
```

Con la aplicación completa levantada (tras integrar P5), repetir la prueba desde el navegador subiendo una portada de evento y descargando un ticket PDF antes y después de `kubectl delete pod -l app=events` y `kubectl delete pod -l app=tickets`.
