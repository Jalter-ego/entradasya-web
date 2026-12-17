# P3 · Secrets, ConfigMap, `auth` y NetworkPolicies

| Archivo | Qué es |
|---|---|
| `configmap.yaml` | `entradasya-config`: configuración NO secreta compartida |
| `secrets.example.yaml` | Referencia de los 4 Secrets y sus keys exactas (sin valores; no se aplica) |
| `scripts/crear-secrets.sh` | Crea/actualiza los 4 Secrets en el clúster sin subir nada a git |
| `auth.yaml` | Deployment (2 réplicas) + Service ClusterIP `auth:3001` |
| `network-policies.yaml` | Denegar todo y abrir solo las llamadas reales entre servicios |

## Contrato para el resto del equipo

- **Etiqueta de pods:** `app: <nombre-del-service>` (`postgres`, `auth`, `events`, …). El Job de migraciones lleva `app: migraciones` en su template. Las NetworkPolicies dependen de esto.
- **Secrets** (keys exactas en `secrets.example.yaml`). Cada servicio referencia **solo su key** con `secretKeyRef`:

| Servicio | `db-passwords` | `internal-tokens` (variable del servicio ← key) | `jwt-keys` |
|---|---|---|---|
| postgres / migraciones | todas | — | — |
| auth | `AUTH_DB_PASSWORD` | — | `auth-private.pem` |
| events | `EVENTS_DB_PASSWORD` | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_EVENTS` | `auth-public.pem` |
| orders | `ORDERS_DB_PASSWORD` | `EVENTS_INTERNAL_TOKEN` ← `TOKEN_ORDERS_EVENTS`, `PAYMENTS_INTERNAL_TOKEN` ← `TOKEN_ORDERS_PAYMENTS`, `TICKETS_INTERNAL_TOKEN` ← `TOKEN_ORDERS_TICKETS`, `NOTIFICATIONS_INTERNAL_TOKEN` ← `TOKEN_ORDERS_NOTIFICATIONS` | `auth-public.pem` |
| payments | `PAYMENTS_DB_PASSWORD` | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_PAYMENTS` | — |
| tickets | `TICKETS_DB_PASSWORD` | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_TICKETS`, `INTERNAL_TOKEN_CHECKIN` ← `TOKEN_CHECKIN_TICKETS` | `auth-public.pem` |
| notification | — | `INTERNAL_TOKEN_ORDERS` ← `TOKEN_ORDERS_NOTIFICATIONS` | — (+ `smtp-credentials`) |
| checkin | `CHECKIN_DB_PASSWORD` | `INTERNAL_TOKEN_CHECKIN` ← `TOKEN_CHECKIN_TICKETS` | `auth-public.pem` |

- **Llave pública en un volumen** (sin exponer la privada):
  ```yaml
  volumes:
    - name: jwt-public
      secret:
        secretName: jwt-keys
        items: [{ key: auth-public.pem, path: auth-public.pem }]
  # env JWT_PUBLIC_KEY_FILE=/run/secrets/jwt/auth-public.pem, mountPath /run/secrets/jwt
  ```
- **ConfigMap:** preferir `configMapKeyRef` con las claves que el servicio usa. `envFrom` funciona, pero le entrega a cada pod todas las claves, incluida la configuración SMTP.

## Uso

```bash
# 1) Secrets (lee deploy/.env y deploy/keys; los genera si faltan; pide Gmail)
./deploy/k8s/scripts/crear-secrets.sh            # o --sin-smtp para probar sin correo
# 2) Config + auth + políticas
kubectl apply -f deploy/k8s/configmap.yaml -f deploy/k8s/auth.yaml -f deploy/k8s/network-policies.yaml
kubectl -n entradasya rollout status deploy/auth
```

Gmail: usa un **App Password** (Cuenta de Google → Seguridad → Verificación en 2 pasos → Contraseñas de aplicaciones), no la contraseña normal. También se puede pasar sin prompt: `SMTP_USER=... SMTP_PASSWORD=... ./crear-secrets.sh`.

## Pruebas de aceptación de P3

```bash
# auth sano, ClusterIP, sin IP externa
kubectl -n entradasya get deploy,svc,pods -l app=auth

# La privada solo está en auth: la pública no se monta en auth y nadie más ve la privada
kubectl -n entradasya exec deploy/auth -- /nodejs/bin/node -e "console.log(require('fs').readdirSync('/run/secrets/jwt'))"

# Login dentro del clúster, desde un pod con la etiqueta de web (las rutas llevan /api/auth)
kubectl -n entradasya run curl --rm -it --restart=Never --image=curlimages/curl -l app=web -- \
  curl -s -X POST http://auth:3001/api/auth/login -H 'content-type: application/json' \
  -d '{"email":"cliente@demo.bo","password":"<clave>"}'

# Resiliencia: con Postgres caído, auth sale del Service (0/1) pero NO se reinicia
kubectl -n entradasya scale statefulset/postgres --replicas=0
kubectl -n entradasya get pods -l app=auth      # READY 0/1, RESTARTS 0
kubectl -n entradasya scale statefulset/postgres --replicas=1   # vuelve a 1/1 solo
```

**Probado el 17-12 en Docker Desktop 4.49 (provisión kind, 1 nodo, k8s 1.31):** los Secrets se crearon con el script; auth quedó `2/2` sin privilegios (uid 65532), con la raíz en solo lectura (`EROFS`) y montando solo `auth-private.pem`; el registro y el login devolvieron un JWT RS256; con Postgres caído quedó `0/1` y sin endpoints, con 0 reinicios, y se recuperó solo; las NetworkPolicies dieron los 5 resultados de la tabla de abajo.

### NetworkPolicies

Necesitan un CNI que las haga cumplir (**EKS:** `vpc-cni` con `enableNetworkPolicy: "true"`; **AKS:** `--network-policy`; **local:** Docker Desktop con provisión **kind**, o `minikube --cni=calico`). Docker Desktop en modo kubeadm las acepta pero **no** las hace cumplir.

| Prueba | Resultado (17-12, kind) |
|---|---|
| pod `app=web` → `auth:3001` | ✅ responde |
| pod intruso (sin etiqueta) → `auth:3001` | ⛔ bloqueado |
| pod intruso → `postgres:5432` | ⛔ bloqueado |
| pod `app=web` → `postgres:5432` | ⛔ bloqueado |
| pod `app=auth` → `postgres:5432` | ✅ abierto |

```bash
# Permitido: un pod con etiqueta app=web llega a auth
kubectl -n entradasya run p-web --rm -it --restart=Never --image=curlimages/curl -l app=web -- \
  curl -s -m 3 http://auth:3001/health
# Bloqueado: un pod "intruso" (sin etiqueta permitida) no llega a auth ni a postgres
kubectl -n entradasya run intruso --rm -it --restart=Never --image=curlimages/curl -- \
  curl -s -m 3 http://auth:3001/health        # -> timeout
kubectl -n entradasya run intruso --rm -it --restart=Never --image=busybox -- \
  nc -zv -w 3 postgres 5432                    # -> timeout
```
