# P2 · Base de datos (`StatefulSet` PostgreSQL) y `Job` de migraciones

| Archivo | Qué es |
|---|---|
| `postgres.yaml` | `ConfigMap` `postgres-init` (`01-crear-bases.sh` + `create-databases.sql`), `Service` `ClusterIP` `postgres:5432` y `StatefulSet` `postgres` con `volumeClaimTemplates` (10Gi) |
| `migraciones-job.yaml` | `Job` `migraciones` (idempotente) con `initContainer` de espera a `postgres:5432` |
| `scripts/cargar-migraciones.sh` | Crea/actualiza en Kubernetes los 7 ConfigMaps de migraciones (`migrations-script` + `migrations-{auth,events,orders,payments,tickets,checkin}`) |

## Decisiones técnicas clave

- **Por qué `StatefulSet` y no `Deployment`:** mantiene identidad estable (`postgres-0`) y asocia un `PersistentVolumeClaim` dedicado (`pgdata-postgres-0`) mediante `volumeClaimTemplates`. Si el pod se elimina o cambia de nodo, vuelve a montar el mismo disco sin perder datos.
- **`PGDATA=/var/lib/postgresql/data/pgdata`:** evita el error de `initdb` por la carpeta `lost+found` presente en volúmenes `ext4` recién creados (AWS EBS / Azure Disk).
- **Sin `storageClassName` fijo:** usa la `StorageClass` por defecto del clúster para funcionar igual en AWS EKS (`gp2`/`gp3`), AKS y clústeres locales (`kind`/`minikube`).
- **Endurecimiento compatible con `postgres:16-alpine`:** corre sin root (`uid/gid/fsGroup 70`), `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` y `emptyDir` en `/var/run/postgresql` y `/tmp`.
- **Probes por TCP (`pg_isready -h 127.0.0.1 -p 5432`):** garantiza que `postgres-0` no pase a `Ready` durante `initdb`/`01-crear-bases.sh` (cuando solo existe el socket Unix), sino únicamente cuando las 6 bases ya fueron creadas y Postgres acepta conexiones TCP.
- **Compatibilidad con NetworkPolicies (P3):** el `StatefulSet` lleva etiqueta `app: postgres` y el template del `Job` lleva `app: migraciones` (ambos en namespace `entradasya`).
- **Detección automática de repos en `cargar-migraciones.sh`:** busca las carpetas `migrations/` tanto en `<padre>/entradasya-<svc>/migrations` como en `<padre>/<svc>/migrations` (o en la ruta pasada con `--repos-dir`).

## Uso

> Prerrequisito: tener el Secret `db-passwords` creado (`./deploy/k8s/scripts/crear-secrets.sh`).

```bash
# 1) Desplegar PostgreSQL (StatefulSet + Service ClusterIP + ConfigMap init)
kubectl apply -f deploy/k8s/postgres.yaml
kubectl -n entradasya rollout status statefulset/postgres

# 2) Cargar migrar.sh y los .sql de los 6 repos en ConfigMaps
./deploy/k8s/scripts/cargar-migraciones.sh
# (Si los 6 repos están en otra carpeta: --repos-dir /ruta/a/los/repos)

# 3) Ejecutar el Job de migraciones y esperar a que termine
kubectl apply -f deploy/k8s/migraciones-job.yaml
kubectl -n entradasya wait --for=condition=complete job/migraciones --timeout=180s
kubectl -n entradasya logs job/migraciones -c migraciones
```

Atajo para recargar ConfigMaps y re-ejecutar el Job (idempotente) en un solo paso:

```bash
./deploy/k8s/scripts/cargar-migraciones.sh --ejecutar
```

## Pruebas de aceptación de P2

```bash
# 1) Postgres sano, ClusterIP sin IP pública y PVC enlazado (Bound)
kubectl -n entradasya get statefulset,svc,pods,pvc -l app=postgres

# 2) Verificar que se crearon las 6 bases y sus 6 usuarios exclusivos
kubectl -n entradasya exec postgres-0 -- \
  psql -U postgres -d postgres -c "\l" -c "\du"

# 3) Verificar que el Job completó y registró las migraciones en las 6 bases
kubectl -n entradasya get job migraciones
kubectl -n entradasya logs job/migraciones -c migraciones
kubectl -n entradasya exec postgres-0 -- sh -c '
  for db in auth_db events_db orders_db payments_db tickets_db checkin_db; do
    echo "=== $db ==="
    psql -U postgres -d "$db" -c "SELECT name, run_on FROM pgmigrations ORDER BY id;"
  done
'

# 4) Idempotencia: volver a correr el Job no falla ni duplica tablas
./deploy/k8s/scripts/cargar-migraciones.sh --ejecutar
# Salida esperada: "[<svc>] ya aplicada: ..." en los 6 servicios

# 5) Persistencia (B5): insertar un registro, borrar postgres-0 y confirmar que sigue ahí
kubectl -n entradasya exec postgres-0 -- \
  psql -U postgres -d auth_db -c "
    INSERT INTO users (id, name, email, password_hash, role)
    VALUES ('00000000-0000-0000-0000-000000000001', 'Prueba Persistencia', 'persistencia@demo.bo', 'hash_demo', 'customer')
    ON CONFLICT (id) DO NOTHING;
  "
kubectl -n entradasya delete pod postgres-0
kubectl -n entradasya rollout status statefulset/postgres
kubectl -n entradasya exec postgres-0 -- \
  psql -U postgres -d auth_db -c "SELECT id, name, email FROM users WHERE email = 'persistencia@demo.bo';"
# Limpieza del registro de prueba:
kubectl -n entradasya exec postgres-0 -- \
  psql -U postgres -d auth_db -c "DELETE FROM users WHERE id = '00000000-0000-0000-0000-000000000001';"
```

**Probado el 18-12 en kind (k8s 1.32.2, Ubuntu 24.04):** `postgres-0` levantó `1/1` sin root (`uid/gid 70`), con raíz en solo lectura y PVC `Bound` (`10Gi`), creando las 6 bases y usuarios exclusivos; el `Job` `migraciones` completó `1/1` aplicando las 8 migraciones en las 6 bases y confirmó idempotencia en una segunda corrida; tras borrar `postgres-0`, los datos persistieron intactos; integrado con P3 (`auth` `2/2 Ready` + `network-policies.yaml` activas), tanto `auth` como el `Job` `migraciones` operaron sin errores.
