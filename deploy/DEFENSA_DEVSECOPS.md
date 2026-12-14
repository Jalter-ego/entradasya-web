# Defensa — Docker Compose, Cosign y Falco

Las tres cosas que pidió el docente: **todos los servicios en Docker Compose**, **imágenes
firmadas** y **Falco**. Todo está en `entradasya-web/deploy/` (web es la única puerta de
entrada, por eso el despliegue vive ahí).

Duración total: **6 a 8 minutos**.

---

## Preparación en tu PC (solo la primera vez)

Hacerlo **el día anterior**: la primera vez descarga varias imágenes y tarda.

**Necesitas:**
- **Windows:** Docker Desktop (con WSL2) y Git Bash. Es lo que está probado.
- **Linux:** Docker Engine con el plugin `docker compose`, y `openssl` (viene en casi todas
  las distros). Los scripts se ejecutan en la terminal normal. Dos detalles:
  - Tu usuario debe poder usar Docker sin `sudo` (estar en el grupo `docker`). Si no,
    ejecuta los scripts con `sudo`.
  - Falco necesita un kernel 5.8 o más nuevo con BTF (Ubuntu 22.04+, Debian 12+, Fedora
    recientes). Para comprobarlo: `uname -r` y `ls /sys/kernel/btf/vmlinux`.
- **Mac:** debería funcionar con Docker Desktop, pero no está probado.

En Linux, Falco también ve los procesos de tu propia PC, así que las reglas que trae de
serie pueden mostrar alertas ajenas a la demo. Las nuestras se filtran con `grep EntradasYa`.

1. Tener los 8 repos **clonados en la misma carpeta, uno al lado del otro**, y en `develop`:
   ```
   alguna-carpeta/
   ├── entradasya-auth/
   ├── entradasya-checkin/
   ├── entradasya-events/
   ├── entradasya-notification/
   ├── entradasya-orders/
   ├── entradasya-payments/
   ├── entradasya-tickets/
   └── entradasya-web/
   ```
   Si ya los tienes, actualízalos. En Git Bash (o la terminal en Linux), desde esa carpeta:
   ```bash
   for d in auth checkin events notification orders payments tickets web; do
     git -C entradasya-$d checkout develop && git -C entradasya-$d pull
   done
   ```
   Si te falta alguno: `git clone -b develop https://github.com/Jalter-ego/entradasya-<nombre>.git`
2. Abrir Docker Desktop y esperar a que diga que está listo.
3. En Git Bash (o la terminal en Linux), generar tus contraseñas y llaves locales (no se suben a git):
   ```bash
   cd entradasya-web/deploy
   ./scripts/generar-env.sh
   ```
4. Probar todo una vez:
   ```bash
   ./scripts/levantar.sh          # 8 × "firma válida" y todo healthy
   ./scripts/demo-falco.sh        # al final deben salir las alertas [EntradasYa]
   docker compose down            # apagar
   ```

**No hace falta** ningún archivo de otro integrante ni acceso a los secrets de GitHub: la
llave pública de Cosign está en el repo y las imágenes firmadas son públicas en GHCR.

**Antes de la defensa, no subas cambios a `develop`.** Cada push vuelve a correr los
pipelines. Si alguno queda en rojo, en Actions mostrarías una ejecución fallida. Las imágenes
firmadas que usa la demo ya están publicadas y no cambian.

---

## Antes de que te toque (checklist)

1. **Docker Desktop** encendido.
2. Abrir **dos terminales** (Git Bash en Windows) en `entradasya-web/deploy`.
3. En una de ellas, dejar todo levantado (tarda unos 30 s):
   ```bash
   ./scripts/levantar.sh
   ```
   Debe terminar con 8 × "firma válida", todos los servicios `healthy` y "Listo: http://localhost:8080".
4. Tener abiertas en el navegador:
   - http://localhost:8080
   - La pestaña **Actions** de un repo, por ejemplo https://github.com/Jalter-ego/entradasya-payments/actions
   - `docker-compose.yml` en VS Code (por si piden ver el archivo)

Si algo falla al levantar: `docker compose down` y otra vez `./scripts/levantar.sh`.
Si dice `Falta .env`, falta el paso 3 de la preparación (`./scripts/generar-env.sh`).

---

## Introducción (30 s)

**Dices:**
> "La tarea tenía tres partes: levantar los 8 servicios con Docker Compose, firmar las
> imágenes con Cosign y validarlas antes de usarlas, e implementar Falco para vigilar los
> contenedores en ejecución. Voy a mostrar cada una funcionando."

---

## Punto 1 — Docker Compose (unos 2 min)

### Muestras
```bash
docker compose ps
```
Todos `healthy`. **Solo `web` tiene `0.0.0.0:8080->8080`**; los demás muestran su puerto
interno, pero sin publicar.

```bash
curl -m 2 localhost:3004/health     # payments: falla, no está expuesto
curl localhost:8080/api/events      # por la puerta de entrada (web): responde 200
```

Si hay tiempo, abre `docker-compose.yml` y señala:
- `networks: intranet`, al final del archivo (la red interna).
- Un `healthcheck`, por ejemplo el de `payments` (`interval: 5s`, `timeout: 3s`, `retries: 5`).
- Los `depends_on` de `web`, todos con `condition: service_healthy`.
- `restart: unless-stopped`.
- Que solo `web` tiene `ports`.

### Dices
> "Los 8 microservicios corren en una red interna, como una intranet. Ningún backend ni la
> base de datos publican puertos: desde afuera no se puede llegar a ellos, como se vio con
> el curl a payments. El único que sale hacia afuera es web, que es la puerta de entrada:
> Nginx sirve la página y enruta cada /api al backend que corresponde, por nombre, dentro
> de la red."
>
> "Cada servicio tiene un healthcheck sobre su endpoint /health real, que además revisa su
> base de datos. Con depends_on y service_healthy se asegura el orden de arranque: primero
> la base, después las migraciones, luego los backends y al final web. Todos tienen
> restart unless-stopped para reiniciarse solos si se caen."
>
> "Las variables de entorno le dicen a cada servicio dónde están los otros: por ejemplo,
> orders recibe EVENTS_URL=http://events:3002."

---

## Punto 2 — Imágenes firmadas con Cosign (unos 2-3 min)

### Muestras en GitHub (Actions)
Abre la última ejecución en verde de `develop`:
- **Etapa 6. Push imagen**: después del `docker push`, paso **Firmar imagen (cosign con par
  de llaves)**. El comando es `cosign sign --key env://COSIGN_PRIVATE_KEY <imagen>@<digest>`.
- **Etapa 7. Verificar firma**: `cosign verify --key env://COSIGN_PUBLIC_KEY <imagen>@<digest>`.

### Dices
> "Firmar la imagen garantiza que lo que se despliega es exactamente lo que construyó y
> escaneó el pipeline. Si alguien entra al registry y cambia la imagen, la firma ya no
> coincide."
>
> "Generamos un par de llaves con cosign generate-key-pair. La llave privada y su
> contraseña están guardadas en GitHub Secrets, y solo el pipeline puede leerlas. Después
> del push, el pipeline firma la imagen por su digest, porque el digest es inmutable; el
> tag se puede mover a otra imagen. Luego otra etapa verifica la firma con la llave
> pública: si la imagen no está firmada o fue alterada, el pipeline queda en rojo."

### Muestras en la terminal
```bash
./scripts/verificar-firmas.sh
```
8 × "firma válida".

```bash
./scripts/verificar-firmas.sh --demo-fallo
```
Muestra dos rechazos:
1. **Imagen sin firma** (una imagen de payments publicada antes de activar la firma): `no signatures found`.
2. **Llave equivocada** (la imagen está firmada, pero no con nuestra llave): la firma no coincide.

### Dices
> "Antes de usar las imágenes, se valida su firma con la llave pública, que sí está en el
> repo porque no es secreta. El script levantar.sh hace esta verificación primero: si una
> sola imagen no tiene firma válida, aborta y no levanta nada. Además, levanta usando el
> digest que acaba de verificar, no el tag, para que nadie pueda cambiar la imagen entre
> la verificación y la descarga."

---

## Punto 3 — Falco (unos 2 min)

### Muestras
**Terminal 1** (las alertas aparecen en vivo):
```bash
docker compose logs -f falco | grep --line-buffered EntradasYa
```
**Terminal 2:**
```bash
./scripts/demo-falco.sh
```

El script simula 6 ataques y en la terminal 1 aparece cada alerta:

| Ataque simulado | Alerta |
|---|---|
| Abrir una shell en web | Shell abierta en contenedor |
| Leer `/etc/shadow` (contraseñas del sistema) | Lectura de archivo sensible |
| Alterar la página web (defacement) | Archivo modificado en contenedor en ejecución |
| Abrir una shell en payments | *Falla: es distroless, no tiene shell* |
| Robar la contraseña de la base con node | Proceso inesperado en microservicio |
| Leer la llave privada de los JWT en auth | Proceso inesperado + Lectura de archivo sensible |

Si piden hacerlo a mano, estos comandos también funcionan en PowerShell:
```bash
docker exec entradasya-web-1 sh -c "id"
docker exec -u root entradasya-web-1 cat /etc/shadow
docker exec -u root entradasya-web-1 sh -c "echo x > /usr/share/nginx/html/x.html"
docker exec entradasya-payments-1 sh
docker exec entradasya-payments-1 /nodejs/bin/node -e "console.log(process.env.DATABASE_URL)"
docker exec entradasya-auth-1 /nodejs/bin/node -e "require('fs').readFileSync('/run/secrets/jwt_private_key')"
```

### Dices
> "Los escáneres revisan la imagen antes de ejecutarla; Falco vigila mientras corre. Está
> en el mismo compose, lee las llamadas al sistema de todos los contenedores directamente
> desde el kernel con eBPF y las compara con reglas. Usamos el driver modern_ebpf porque
> funciona en WSL2 sin compilar módulos del kernel."
>
> "Además de las reglas que trae Falco, creamos reglas propias en falco_rules.local.yaml:
> detecta si alguien abre una shell, lee archivos sensibles como /etc/shadow o la llave de
> los JWT, modifica archivos de la aplicación en ejecución o lanza procesos extraños en
> los backends."

### Remate
> "En los backends ni siquiera se puede abrir una shell, porque usan imágenes distroless,
> sin shell ni herramientas. Pero aunque un atacante use node para robar credenciales,
> Falco lo detecta igual."

---

## Cierre (15 s)

> "En resumen: Compose levanta los 8 servicios aislados detrás de una sola puerta de
> entrada; Cosign garantiza que solo se despliegan imágenes firmadas por nuestro
> pipeline; y Falco detecta en tiempo real cualquier comportamiento sospechoso dentro de
> los contenedores."

---

## Preguntas probables

### Docker Compose

**¿Por qué solo web expone puerto?**
> Porque es la única puerta de entrada. Si un backend o la base estuvieran expuestos, se
> podría saltar el gateway e ir directo a ellos. Así se reduce la superficie de ataque.

**¿Qué es un healthcheck y por qué no basta con que el contenedor esté "Up"?**
> Un contenedor puede estar "Up" con la aplicación colgada o sin conexión a la base. El
> healthcheck consulta el endpoint /health de la aplicación cada 5 segundos: si no
> responde 5 veces seguidas, Docker lo marca como unhealthy.

**¿Para qué sirve `depends_on` con `service_healthy`?**
> Para que un servicio arranque solo cuando del que depende ya está sano, no solo
> iniciado. Por ejemplo, orders espera a events, payments, tickets y notification.

**¿Por qué `migraciones` no tiene `restart: unless-stopped`?**
> Es un trabajo de una sola vez: crea las tablas y termina con código 0. Con unless-stopped
> se reiniciaría en bucle; con on-failure solo reintenta si falló.

**¿Por qué los healthchecks de los backends usan `node -e fetch(...)` y no curl?**
> Porque las imágenes son distroless: no tienen curl, wget ni shell. Se usa node, que es lo
> único que traen.

**¿Qué diferencia hay entre `unless-stopped`, `always`, `on-failure` y `no`?**
> `no` nunca reinicia; `always` siempre reinicia; `on-failure` reinicia solo si salió con
> error; `unless-stopped` reinicia siempre, salvo que lo hayas detenido a mano.

### Cosign

**¿Qué pasa si una imagen no está firmada?**
> En el pipeline, la etapa 7 falla y queda en rojo. En el despliegue, levantar.sh aborta
> antes de levantar nada.

**¿Por qué firman el digest y no el tag?**
> El tag (`:develop`) es una etiqueta que se puede mover a otra imagen; el digest
> (`sha256:...`) es el hash del contenido y no cambia.

**¿Dónde está la llave privada?**
> Solo en GitHub Secrets (`COSIGN_PRIVATE_KEY`, cifrada con `COSIGN_PASSWORD`). En el repo
> solo está la pública (`cosign/cosign.pub`), que sirve para verificar, no para firmar.

**¿Qué secrets usan?**
> `COSIGN_PRIVATE_KEY`, `COSIGN_PASSWORD` y `COSIGN_PUBLIC_KEY`, cargados en los 8 repos.

**¿Qué pasa si alguien roba la imagen del registry y la modifica?**
> Al modificarla cambia su digest, así que la firma ya no corresponde y la verificación
> falla. Para firmar la imagen alterada necesitaría la llave privada, que no tiene.

### Falco

**¿Falco previene o detecta?**
> Detecta y alerta en tiempo real; no bloquea. Es la última capa: si algo se escapó de los
> escáneres, nos enteramos al momento.

**¿Por qué Falco necesita `privileged` y montar `/proc` y el socket de Docker?**
> Para cargar su programa eBPF en el kernel y leer las llamadas al sistema necesita
> privilegios. El socket de Docker lo usa para saber a qué contenedor pertenece cada
> evento y mostrar su nombre en la alerta.

**¿Por qué no se puede abrir una shell en los backends?**
> Usan imágenes distroless: no tienen shell ni herramientas. Es una defensa más. Aun así,
> Falco detecta si alguien ejecuta procesos con node.

**¿Qué es el aviso "TOCTOU mitigation" al arrancar Falco?**
> Es normal en el kernel de WSL2: le faltan algunos tracepoints opcionales. La detección
> funciona igual, como se ve en la demo.

**¿Las alertas salen también con el uso normal del sistema?**
> No. Ajustamos las reglas para excluir el healthcheck y el arranque de los contenedores;
> en funcionamiento normal no hay alertas, solo cuando alguien hace algo fuera de lo
> esperado.

---

## Anexo — Excepciones del escáner OSV (no es de esta tarea)

Al subir los cambios de Cosign, 6 pipelines se frenaron en la etapa 5 (OSV-Scanner, de una
entrega anterior). La causa fueron 2 vulnerabilidades nuevas de `glibc` en la imagen base
distroless de Google. Se resolvió igual que ya estaba en events: excepciones temporales
en `osv-exceptions.json`, con vencimiento el 15/12.

**Si preguntan por qué hay excepciones:**
> "El escáner detectó 2 vulnerabilidades de glibc en la imagen base distroless y frenó el
> pipeline. El parche ya existe en Debian, pero la imagen distroless de Google todavía no
> se reconstruyó. Las aceptamos temporalmente, documentadas y con fecha de vencimiento,
> para no quedarnos sin despliegue. El 15/12 vuelven a bloquear solas, y cualquier otra
> vulnerabilidad sigue frenando el pipeline."
