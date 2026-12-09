# Despliegue local de EntradasYa (Docker Compose + Cosign + Falco)

Levanta los 8 microservicios con las imágenes **firmadas** que publica cada pipeline en
GHCR, verifica las firmas antes de usarlas y vigila los contenedores en ejecución con Falco.

## Requisitos

- Docker Desktop (en Windows, con WSL2).
- Los repos clonados uno al lado del otro (`entradasya-auth`, `entradasya-events`, …,
  `entradasya-web`): el compose lee de ahí las migraciones SQL de cada servicio.
- Git Bash para los scripts (en Windows viene con Git).

## Uso

```bash
cd entradasya-web/deploy
./scripts/generar-env.sh     # una sola vez: .env (claves y tokens) y llaves JWT en keys/
./scripts/levantar.sh        # verifica firmas con cosign → levanta con los digests verificados
```

Abrir http://localhost:8080. Para apagar: `docker compose down` (y `-v` para borrar los datos).

## Qué hay

| Archivo | Para qué |
|---|---|
| `docker-compose.yml` | 8 servicios + Postgres + migraciones + Mailpit + Falco en la red interna `intranet` |
| `postgres/` | Crea las 6 bases con sus usuarios exclusivos y aplica las migraciones de cada repo |
| `cosign/cosign.pub` | Llave pública para verificar las firmas (la privada está solo en GitHub Secrets) |
| `falco/falco_rules.local.yaml` | Reglas propias de seguridad en tiempo de ejecución |
| `scripts/` | `generar-env`, `levantar`, `verificar-firmas`, `demo-falco`, `generar-llaves-cosign`, `cargar-secrets-github` |

### Red

- Todo corre en la red `intranet` (bridge). **Solo `web` publica un puerto** (`8080:8080`);
  Nginx sirve la SPA y enruta `/api/*` a los backends por nombre (`auth:3001`, …).
- Ningún backend ni la base tienen `ports`: desde el host no se puede llegar a ellos.
- `/internal/*` está bloqueado en Nginx: payments y notification solo los llama orders.

### Arranque y salud

- Cada servicio tiene `healthcheck` sobre su `/health` real (cada 5 s, timeout 3 s, 5
  reintentos). Los backends son *distroless* (sin shell ni curl), así que el chequeo usa
  `node -e fetch(...)`; web usa `wget` contra el `/health` de Nginx.
- `depends_on` con `service_healthy`: postgres → migraciones → backends → orders → web.
- `restart: unless-stopped` en todos, salvo `migraciones`, que es un trabajo de una sola
  vez (`on-failure`: si terminó bien no debe reiniciarse en bucle).

## Cosign: firma de imágenes

Cada pipeline, después del `docker push`, firma la imagen **por digest** con la llave
privada y luego un job aparte la verifica con la pública; si no está firmada, falla.

**GitHub Secrets** (en cada uno de los 8 repos):

| Secret | Contenido |
|---|---|
| `COSIGN_PRIVATE_KEY` | contenido de `cosign.key` (cifrada con la contraseña) |
| `COSIGN_PASSWORD` | contraseña de `cosign.key` |
| `COSIGN_PUBLIC_KEY` | contenido de `cosign.pub` |

- Generar el par (una vez): `./scripts/generar-llaves-cosign.sh <carpeta-fuera-de-git>`
- Cargar los secrets (solo el dueño de los repos puede): `./scripts/cargar-secrets-github.sh <carpeta>`

Verificación local:

```bash
./scripts/verificar-firmas.sh              # las 8 imágenes deben dar "firma válida"
./scripts/verificar-firmas.sh --demo-fallo # imagen sin firma y llave equivocada: RECHAZADAS
```

## Falco: seguridad en tiempo de ejecución

Falco corre como un servicio más (`privileged`, driver `modern_ebpf`, que funciona en
WSL2 sin compilar módulos del kernel) y lee las llamadas al sistema de todos los
contenedores. Reglas propias (`falco/falco_rules.local.yaml`):

| Regla | Detecta |
|---|---|
| Shell en un contenedor | `docker exec ... sh` en cualquier contenedor de EntradasYa |
| Lectura de archivo sensible | `/etc/shadow`, `/etc/sudoers` o la llave privada de los JWT |
| Modificación de archivos en ejecución | escritura en la web, el código o binarios del sistema |
| Proceso inesperado en microservicio | cualquier proceso extra en un backend (solo debe correr node) |

```bash
docker compose logs -f falco | grep --line-buffered EntradasYa   # terminal 1
./scripts/demo-falco.sh                                          # terminal 2
```

Los avisos `TOCTOU mitigation` al arrancar Falco son normales en WSL2: la detección
funciona igual.
