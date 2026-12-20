# P5 — Core transaccional, Gmail SMTP y escalado (`orders`, `payments`, `notification`)

| Archivo | Tarea | Qué es |
|---|---|---|
| `orders.yaml` | E1 | Deployment + Service ClusterIP `orders:3003` (imagen `:dev`) |
| `payments.yaml` | E2 | Deployment + Service ClusterIP `payments:3004` |
| `notification.yaml` | E3 | Deployment + Service ClusterIP `notification:3006`, Gmail SMTP por TLS |
| `hpa-orders.yaml` | E5 (opcional) | HPA de orders: 1–4 réplicas, CPU objetivo del 70% |
| `kustomization.yaml` | Integración | Habilita los tres manifiestos de P5 |
| `scripts/desplegar.sh` | Integración | Aplica el HPA opcional solo si hay métricas disponibles |

## Decisiones técnicas

- **Imágenes existentes de GHCR:** `orders:dev`, `payments:develop` y `notification:develop`. No se modifica ni reconstruye el código de las aplicaciones.
- **Red interna:** los tres Services son ClusterIP; `orders` llama a events, payments, tickets y notification usando los DNS internos definidos en P3. Payments y notification son servicios internos, sin exposición pública. Las etiquetas `app: <servicio>` respetan las NetworkPolicies.
- **Secrets de mínimo privilegio:** cada servicio recibe solo sus claves. Orders monta únicamente `auth-public.pem` en `/run/secrets/jwt_public_key`; la llave privada nunca se monta.
- **Hardening:** uid/gid 65532, nonroot, seccomp RuntimeDefault, sin token de ServiceAccount, raíz de solo lectura, sin escalado de privilegios, capacidades eliminadas y `emptyDir` en `/tmp`. Los servicios no requieren PVC.
- **Probes:** startup, readiness y liveness comprueban `GET /health` conforme al plan. Orders y payments verifican sus tablas; notification verifica SMTP. Una caída prolongada de esas dependencias puede causar reinicios por liveness. En notification el timeout de cada probe supera los 4000 ms de SMTP y se espacian las comprobaciones.
- **Recursos y escalado:** cada Deployment inicia con una réplica y solicita 50m CPU/128Mi RAM (límite 500m/256Mi). Orders puede escalar a tres réplicas manualmente o usar el HPA. El 70% se calcula respecto al request de CPU, no al límite.

## Variables y Secrets usados

| Servicio | ConfigMap `entradasya-config` | Secrets |
|---|---|---|
| orders | `DATABASE_SSL`, `JWT_ALG`, `JWT_ISSUER`, `JWT_AUDIENCE`, `EVENTS_URL`, `PAYMENTS_URL`, `TICKETS_URL`, `NOTIFICATIONS_URL` | `db-passwords/ORDERS_DB_PASSWORD`; `internal-tokens/TOKEN_ORDERS_EVENTS`, `TOKEN_ORDERS_PAYMENTS`, `TOKEN_ORDERS_TICKETS`, `TOKEN_ORDERS_NOTIFICATIONS`; `jwt-keys/auth-public.pem` |
| payments | `DATABASE_SSL` | `db-passwords/PAYMENTS_DB_PASSWORD`; `internal-tokens/TOKEN_ORDERS_PAYMENTS` |
| notification | `PUBLIC_WEB_URL`, `MAIL_TIMEZONE`, `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURE`, `SMTP_TIMEOUT_MS` | `internal-tokens/TOKEN_ORDERS_NOTIFICATIONS`; `smtp-credentials/SMTP_USER`, `SMTP_PASSWORD`, `MAIL_FROM` |

Las contraseñas de PostgreSQL se leen primero del Secret y luego se expanden en `DATABASE_URL`. Los tokens de orders se exponen con los nombres de variables que el código ya espera: `EVENTS_INTERNAL_TOKEN`, `PAYMENTS_INTERNAL_TOKEN`, `TICKETS_INTERNAL_TOKEN`, `NOTIFICATIONS_INTERNAL_TOKEN`. Payments y notification reciben su respectivo token como `INTERNAL_TOKEN_ORDERS`.

## Despliegue individual (Docker Desktop / kind / EKS)

Desde la raíz de `entradasya-web`, en Git Bash o Linux, con el clúster correcto seleccionado y la base/migraciones de P2 terminadas:

```bash
kubectl config current-context
kubectl -n entradasya get job migraciones
# P3 debe haber creado los Secrets reales y aplicado el ConfigMap.
kubectl -n entradasya get secret db-passwords internal-tokens jwt-keys smtp-credentials
kubectl -n entradasya get configmap entradasya-config

kubectl apply -f deploy/k8s/payments.yaml -f deploy/k8s/notification.yaml -f deploy/k8s/orders.yaml
kubectl -n entradasya rollout status deployment/payments --timeout=240s
kubectl -n entradasya rollout status deployment/notification --timeout=240s
kubectl -n entradasya rollout status deployment/orders --timeout=240s
kubectl -n entradasya get deploy,svc,pods -l 'app in (orders,payments,notification)'
```

Para el despliegue completo, usar el script de P1, que verifica las firmas y respeta el orden de despliegue:

```bash
./deploy/k8s/scripts/desplegar.sh
```

### Gmail SMTP (E3)

- Ejecutar `./deploy/k8s/scripts/crear-secrets.sh` de P3 si aún no se han creado las credenciales. El script solicita la cuenta Gmail y su App Password (16 caracteres, con verificación en dos pasos habilitada), sin mostrar la contraseña. No usar `--sin-smtp` para esta prueba ni guardar credenciales en Git.
- El ConfigMap existente configura `smtp.gmail.com:465`, `SMTP_SECURE=true` y `SMTP_TIMEOUT_MS=4000`. No se declara `SMTP_ALLOW_INSECURE` ni se despliega Mailpit. El clúster necesita salida hacia Gmail por TCP 465.
- Cuando web obtenga su DNS de LoadBalancer, el script de P1 actualiza `PUBLIC_WEB_URL` y reinicia notification. Si se despliega individualmente en EKS:

```bash
ELB=$(kubectl -n entradasya get svc web -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
if [ -n "$ELB" ]; then
  kubectl -n entradasya patch configmap entradasya-config --type merge -p "{\"data\":{\"PUBLIC_WEB_URL\":\"http://$ELB\"}}"
  kubectl -n entradasya rollout restart deployment/notification
  kubectl -n entradasya rollout status deployment/notification
fi
```

En Docker Desktop usar `http://localhost` como URL pública si web responde allí (en lugar del DNS de EKS).

## Pruebas de aceptación (E4)

### Autocuración y escalado manual

En el clúster de pruebas, sin compras en curso:

```bash
# Si había HPA, retirarlo temporalmente para que no revierta el escalado manual.
kubectl -n entradasya delete hpa orders --ignore-not-found
kubectl -n entradasya get pods -l 'app in (orders,payments)'
kubectl -n entradasya delete pod -l app=orders
kubectl -n entradasya rollout status deployment/orders --timeout=180s
kubectl -n entradasya delete pod -l app=payments
kubectl -n entradasya rollout status deployment/payments --timeout=180s
kubectl -n entradasya get pods -l 'app in (orders,payments)'
# Esperado: pods nuevos, Ready 1/1.

kubectl -n entradasya scale deployment orders --replicas=3
kubectl -n entradasya rollout status deployment/orders --timeout=180s
kubectl -n entradasya get deployment orders
kubectl -n entradasya get pods -l app=orders
kubectl -n entradasya get endpointslices -l kubernetes.io/service-name=orders
# Esperado: Deployment 3/3 y tres pods Ready, sin cambiar el Service.
kubectl -n entradasya scale deployment orders --replicas=1
kubectl -n entradasya rollout status deployment/orders --timeout=180s
```

### Compra y recepción real del correo (P5 + P6)

Con auth, events, tickets, checkin y web funcionando y los datos demo cargados:

```bash
./deploy/k8s/scripts/cargar-datos-demo.sh
# Sustituir por una cuenta propia y la URL pública real del entorno.
E2E_EMAIL=tu.correo@gmail.com node deploy/k8s/scripts/e2e-k8s.mjs 'http://<DNS-del-ELB>'
kubectl -n entradasya logs deployment/notification --since=10m
```

En Docker Desktop sustituir la URL del ejemplo por `http://localhost`. Comprobar además en la bandeja (incluido spam) que el correo de confirmación corresponde a la orden comprada y enlaza a `<PUBLIC_WEB_URL>/mis-entradas`. Una compra exitosa o una probe saludable no prueban por sí solas la entrega del correo.

### HPA opcional (E5)

```bash
kubectl -n entradasya top pods
# Solo si el comando anterior devuelve métricas:
kubectl apply -f deploy/k8s/hpa-orders.yaml
kubectl -n entradasya get hpa orders
kubectl -n entradasya describe hpa orders
```

Esperado: objetivo CPU 70%, mínimo 1, máximo 4; con carga suficiente y métricas disponibles el número de réplicas se ajusta automáticamente. Si se omite por falta de Metrics Server, los tres Deployments siguen funcionando y puede ejecutarse el escalado manual.

## Evidencias

| Prueba | Resultado |
|---|---|
| E1–E3: renderizado de los tres manifiestos integrados con Kustomize | Correcto (`kubectl kustomize deploy/k8s`, exit 0) |
| E1-E3 y E5: validación de los manifiestos contra la API de Kubernetes | Correcto (`kubectl apply --dry-run=server`), Docker Desktop kubeadm v1.32.2, 1 nodo Ready |
| E1–E2: arranque de orders y payments | Correcto: ambos Ready 1/1, sin reinicios; migraciones completadas |
| E1–E3: Services internos | Correcto: orders (3003), payments (3004), notification (3006) son ClusterIP sin EXTERNAL-IP |
| E1: JWT y usuario del contenedor | Correcto: uid 65532, llave pública presente y llave privada ausente |
| E4: autocuración de payments | Correcto: se borró `payments-75f4b9547-vltjq`; se creó `payments-75f4b9547-5h5hp`, Ready 1/1 |
| E4: autocuración de orders | Correcto: se borró `orders-d989c9bbd-9t9nl`; se creó `orders-d989c9bbd-4f8j8`, Ready 1/1 |
| E4: escalado manual de orders | Correcto: 3/3 réplicas disponibles, 3 pods Ready y 3 endpoints del Service; se restauró 1 réplica |
| E3: Gmail SMTP | Correcto: TLS a smtp.gmail.com:465, autenticación SMTP verificada, `notification` Ready 1/1. Se corrigió una App Password incompleta (EAUTH 535) recreando el Secret y reiniciando el Deployment |
| E4: compra y envío real por Gmail | Correcto: compra pagada, reintento idempotente y `purchase_email_sent` (HTTP 200, 2591 ms). Pendiente solo de confirmar la recepción en la bandeja de Gmail |
| E4: flujo E2E de integración con P6 | Correcto: 14/14 pasos, incluido PDF (18822 bytes), check-in y control de acceso |
| E5: HPA con métricas | Renderizado y validación de servidor correctos; `kubectl top pods` indica Metrics API no disponible, por lo que no se aplica |

El 20-12 se comprobó la conexión al contexto `docker-desktop` (kubeadm v1.32.2). PostgreSQL quedó Ready con PVC Bound y el Job de migraciones completó las seis bases. Se desplegaron las imágenes publicadas, incluido el tag `:dev` de orders. Web quedó 2/2 con LoadBalancer en `http://localhost` y se actualizó `PUBLIC_WEB_URL` en el ConfigMap. La comprobación de firmas corresponde a P1 y no se ejecutó en esta prueba local. No se registran como aprobadas las pruebas pendientes.

**Evidencia de compra local:** orden `266cb6a6-c86d-4dd7-9573-b5870bc7d49f`. El script E2E informó `E2E OK · 14 pasos`. Para esa misma orden, notification registró `purchase_email_sent` y `POST /internal/notifications/purchase` con estado 200; orders registró `notification_sent`. No se incluyen direcciones de correo ni credenciales en esta evidencia.

G2 (Falco) no se incluye: es opcional y queda fuera de este avance.

## Para el resto del equipo

- **P1:** los tres servicios ya están en Kustomize y el script de despliegue los contempla; el HPA no es requisito para levantar la aplicación.
- **P6:** ejecutar el E2E por la URL pública y coordinar con P5 la revisión de la bandeja de Gmail.
