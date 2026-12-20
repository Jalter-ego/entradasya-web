# P6 · Gateway `web` + LoadBalancer, `checkin` y pruebas E2E

| Archivo | Qué es |
|---|---|
| `nginx-k8s-configmap.yaml` | ConfigMap `nginx-k8s-conf`: el `nginx.conf` de la imagen adaptado a Kubernetes (kube-dns + FQDN) |
| `web.yaml` | Deployment `web` (2 réplicas, nginx sin root) + Service **LoadBalancer** `80 → 8080`, la única puerta pública |
| `checkin.yaml` | Deployment `checkin` (2 réplicas) + Service ClusterIP `checkin:3007` |
| `scripts/cargar-datos-demo.sh` | Carga las 3 cuentas y los 7 eventos de demo (equivale a `pnpm run seed` de auth y events) |
| `scripts/e2e-k8s.mjs` | Prueba de punta a punta por la URL pública: login → compra → PDF → check-in |
| `scripts/verificar-superficie.sh` | Falla si algo distinto de `web` queda expuesto fuera del clúster |

## Decisiones técnicas clave

- **Misma imagen firmada que en Docker Compose.** No se reconstruye `entradasya-web`: el ConfigMap reemplaza `/etc/nginx/http.d/default.conf` (montado con `subPath`). Solo cambian dos cosas respecto a `nginx.conf`:
  - **Resolver:** `resolver kube-dns.kube-system.svc.cluster.local` reemplaza al DNS de Docker (`127.0.0.11`), que no existe en Kubernetes.
  - **Upstreams con FQDN** (`http://auth.entradasya.svc.cluster.local:3001`). El `resolver` de Nginx **no** usa los dominios `search` de `/etc/resolv.conf`, así que `http://auth:3001` no resolvería.
- **`set $up …; proxy_pass $up;`:** el nombre se resuelve en cada petición (caché de 10 s). Nginx arranca aunque un backend todavía no exista, y un backend caído solo da `502` en su ruta.
- **`/health` lo responde Nginx sin consultar backends.** Las 3 probes de `web` no dependen de auth, events, etc.: un backend caído no reinicia `web` ni lo saca del LoadBalancer.
- **`web` sin root y con la raíz en solo lectura:**
  - Corre con el usuario `nginx` de Alpine (**uid 101 / gid 102**, verificado con `id nginx` en la imagen), con `drop: [ALL]` y seccomp `RuntimeDefault`.
  - Solo escribe en 3 `emptyDir`: `/run/nginx` (pid), `/var/lib/nginx/tmp` (buffers de proxy y subida de portadas de hasta 10 MB) y `/tmp`. Las rutas salen de `nginx -V`. Los logs ya van a stdout y stderr.
  - El warning `the "user" directive makes sense only if the master process runs with super-user privileges` es esperado (también sale en Compose).
- **`preStop: sleep 5`** en `web`: da tiempo a que el LoadBalancer deje de mandarle tráfico antes de que Nginx cierre. La imagen usa `STOPSIGNAL SIGQUIT`, que termina las peticiones en curso.
- **Service `web` sin anotaciones de AWS:** el mismo YAML sirve en EKS (crea un ELB), en Docker Desktop (queda en `http://localhost`) y en minikube (`minikube tunnel`).
- **`checkin`** sigue el contrato de P3, igual que `auth.yaml`:
  - Monta **solo** `auth-public.pem` y referencia solo sus claves: `CHECKIN_DB_PASSWORD`, `TOKEN_CHECKIN_TICKETS` como `INTERNAL_TOKEN_CHECKIN` y `TICKETS_URL` del ConfigMap.
  - La readiness usa `/health`, que consulta la tabla `checkins`, así que checkin queda Ready solo después de las migraciones. La liveness es TCP, para que una caída de Postgres no lo reinicie en bucle.
- **Datos demo sin la imagen de herramientas.** Las imágenes de producción son distroless (sin `tsx` ni `scripts/seed.ts`). Por eso el script:
  - calcula el hash **scrypt** dentro del pod de `auth`, con el mismo node y los mismos parámetros de `src/password.ts`, pasando la contraseña por **stdin**;
  - inserta con `psql` en `postgres-0`, con los mismos IDs y reglas de idempotencia que los seeds originales.

## Desplegar (Docker Desktop / kind / EKS)

> Requisitos: `kubectl` conectado al clúster; los repos de los servicios junto a `entradasya-web` (en `develop`) para las migraciones; `node` 18+ para el E2E.

```bash
# 1) Base (P3 + P2). Sin Gmail: --sin-smtp (notification no arranca sin smtp-credentials)
./deploy/k8s/scripts/crear-secrets.sh --sin-smtp
kubectl apply -f deploy/k8s/configmap.yaml -f deploy/k8s/postgres.yaml
kubectl -n entradasya rollout status statefulset/postgres
./deploy/k8s/scripts/cargar-migraciones.sh --ejecutar
kubectl -n entradasya wait --for=condition=complete job/migraciones --timeout=180s

# 2) Backends (auth de P3, checkin de P6; events/tickets de P4 y orders/payments/notification de P5)
kubectl apply -f deploy/k8s/auth.yaml -f deploy/k8s/checkin.yaml
kubectl -n entradasya rollout status deploy/auth
kubectl -n entradasya rollout status deploy/checkin

# 3) Gateway público (al final: depende de que existan los Services de los backends)
kubectl apply -f deploy/k8s/nginx-k8s-configmap.yaml -f deploy/k8s/web.yaml
kubectl -n entradasya rollout status deploy/web
kubectl -n entradasya get svc web          # EXTERNAL-IP: DNS del ELB en EKS

# 4) Aislamiento de red (P3) y datos de demo
kubectl apply -f deploy/k8s/network-policies.yaml
./deploy/k8s/scripts/cargar-datos-demo.sh  # contraseña: grep DEMO_PASSWORD deploy/.env
```

**Si Docker Desktop recrea el clúster** (al reiniciar o con *Reset Kubernetes*), el namespace desaparece. Hay que repetir los pasos 1 a 4. `deploy/.env` y `deploy/keys/` se reutilizan, así que las contraseñas no cambian.

**Tras editar `nginx-k8s-configmap.yaml`:** los montajes con `subPath` no se actualizan solos.

```bash
kubectl apply -f deploy/k8s/nginx-k8s-configmap.yaml
kubectl -n entradasya rollout restart deployment web
```

### En AWS EKS: URL pública para el correo

El enlace del correo de compra sale de `PUBLIC_WEB_URL`. Cuando el ELB tenga DNS:

```bash
ELB=$(kubectl -n entradasya get svc web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
kubectl -n entradasya patch configmap entradasya-config -p "{\"data\":{\"PUBLIC_WEB_URL\":\"http://$ELB\"}}"
kubectl -n entradasya rollout restart deployment notification
```

## Pruebas de aceptación de P6

```bash
# (2) Todo saludable: pods Running y READY, job/migraciones Complete
kubectl -n entradasya get all

# (3) Superficie mínima: solo web es LoadBalancer; el resto ClusterIP; sin Ingress ni hostPort
./deploy/k8s/scripts/verificar-superficie.sh

# (6) E2E por la URL pública. En Docker Desktop: http://localhost · en EKS: http://<DNS-del-ELB>
node deploy/k8s/scripts/e2e-k8s.mjs http://localhost
# Para recibir el correo de compra en Gmail (registra esa cuenta como cliente):
E2E_EMAIL=tu.correo@gmail.com node deploy/k8s/scripts/e2e-k8s.mjs http://<DNS-del-ELB>
```

El E2E verifica, en orden:
1. **Gateway:** `/health`, la SPA, y que `/internal`, payments y notification den `404`.
2. **Cuentas:** login de cliente y portero, y que una contraseña incorrecta dé `401`.
3. **Catálogo.**
4. **Compra:** queda `paid`, y el reintento con la misma `Idempotency-Key` devuelve la misma orden.
5. **Entradas:** entrada emitida y PDF válido (empieza con `%PDF`).
6. **Check-in:** el primero da `201`, el repetido `409 ALREADY_USED` y el de un cliente `403`.

Corta en el primer paso que falla y dice cuál fue.

### Checkin y NetworkPolicies

```bash
# Solo la llave pública montada, sin root y con la raíz de solo lectura
# (en Git Bash anteponer MSYS_NO_PATHCONV=1 para que no reescriba /nodejs/bin/node)
kubectl -n entradasya exec deploy/checkin -- /nodejs/bin/node -e \
  "const fs=require('fs');console.log(fs.readdirSync('/run/secrets/jwt'),process.getuid());try{fs.writeFileSync('/app/x','x')}catch(e){console.log(e.code)}"

# Permitido: pod con etiqueta app=web -> checkin
kubectl -n entradasya run p-web --rm -it --restart=Never --image=curlimages/curl -l app=web -- \
  curl -s -m 5 http://checkin:3007/health
# Bloqueado: orders o un pod sin etiqueta -> checkin (timeout)
kubectl -n entradasya run p-orders --rm -it --restart=Never --image=curlimages/curl -l app=orders -- \
  curl -s -m 5 http://checkin:3007/health
```

## Evidencias

**Probado el 19 y 20-12 en Docker Desktop 4.46 (provisión kind, 1 nodo, k8s 1.31.1, kindnet):**

| Prueba | Resultado |
|---|---|
| `nginx -t` con el ConfigMap, raíz de solo lectura, uid 101, `--cap-drop ALL` | ✅ sintaxis OK; `/health` 200, SPA 200, `/internal` y `/api/payments` 404 |
| `web` desplegado | ✅ `2/2`; Service `LoadBalancer` responde en `http://localhost` |
| `checkin` desplegado | ✅ `2/2`, ClusterIP sin `EXTERNAL-IP`; `/health` 200; `POST /api/checkin` sin token → `401` |
| Llave y privilegios de `checkin` | ✅ solo `auth-public.pem`; uid/gid 65532; escribir en la raíz → `EROFS` |
| pod `app=web` → `checkin:3007` | ✅ responde 200 |
| pod `app=orders` / sin etiqueta → `checkin:3007` | ⛔ bloqueado (timeout) |
| `cargar-datos-demo.sh` ×2 | ✅ idempotente; 3 cuentas con su rol y 7 eventos con 12 sectores |
| Login de las 3 cuentas de demo contra auth | ✅ `200` con JWT del rol correcto (el hash scrypt es compatible) |
| `verificar-superficie.sh` | ✅ pasa; con un NodePort de prueba hacia auth **falla** (exit 1) |
| `e2e-k8s.mjs http://localhost` | ✅ pasos 1–6 (gateway y cuentas) · ⏳ desde el catálogo, pendiente de events/orders/payments/tickets/notification (P4 y P5) |

> Nota local: en Docker Desktop la `EXTERNAL-IP` que muestra `kubectl` (p. ej. `172.21.0.5`) es interna de la red de Docker. Desde Windows se entra por `http://localhost`.

**Pendiente en el clúster de integración (EKS):** E2E completo con correo real por Gmail (con P5) y captura del DNS del ELB.

## Para el resto del equipo

- **P1:** agregar a `kustomization.yaml` y a `desplegar.sh` los archivos `nginx-k8s-configmap.yaml`, `web.yaml` y `checkin.yaml`, con `web` al final. `limpiar.sh` debe borrar `svc/web` antes de destruir el clúster, para no dejar un ELB huérfano.
- **P4 / P5:** con sus manifiestos aplicados, `node deploy/k8s/scripts/e2e-k8s.mjs` recorre todo el flujo. Cada pod debe llevar la etiqueta `app: <service>`, que usan las NetworkPolicies.
- **P5:** el repo `entradasya-orders` solo tiene ramas `develop` y `master`. Hay que confirmar que el tag `entradasya-orders:dev` existe en GHCR.
