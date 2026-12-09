#!/usr/bin/env bash
# Dispara en vivo las reglas de falco/falco_rules.local.yaml y muestra las alertas.
# Para verlas en tiempo real, en OTRA terminal (desde deploy/):
#   docker compose logs -f falco | grep --line-buffered EntradasYa
set -uo pipefail
export MSYS_NO_PATHCONV=1          # Git Bash en Windows: no convertir rutas /x/y
cd "$(dirname "$0")/.."

paso() { echo; echo "=== $1"; echo "\$ $2"; sleep 1; }
SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

paso "1. Shell dentro del contenedor web" \
     "docker exec entradasya-web-1 sh -c 'id; hostname'"
docker exec entradasya-web-1 sh -c 'id; hostname'

paso "2. Lectura de /etc/shadow (hashes de contraseñas)" \
     "docker exec -u root entradasya-web-1 cat /etc/shadow"
docker exec -u root entradasya-web-1 cat /etc/shadow >/dev/null && echo "(contenido leído)"

paso "3. Modificación de la web en ejecución (defacement)" \
     "docker exec -u root entradasya-web-1 sh -c 'echo hackeado > /usr/share/nginx/html/hackeado.html'"
docker exec -u root entradasya-web-1 sh -c 'echo hackeado > /usr/share/nginx/html/hackeado.html; rm -f /usr/share/nginx/html/hackeado.html'

paso "4. Intento de shell en un backend distroless (no tiene shell: falla)" \
     "docker exec entradasya-payments-1 sh"
docker exec entradasya-payments-1 sh 2>&1 | tail -1

paso "5. Robo de credenciales con node dentro del backend" \
     "docker exec entradasya-payments-1 /nodejs/bin/node -e \"console.log(process.env.DATABASE_URL)\""
docker exec entradasya-payments-1 /nodejs/bin/node -e "console.log(process.env.DATABASE_URL.replace(/:[^:@]+@/, ':****@'))"

paso "6. Lectura de la llave privada de los JWT en auth" \
     "docker exec entradasya-auth-1 /nodejs/bin/node -e \"require('fs').readFileSync('/run/secrets/jwt_private_key')\""
docker exec entradasya-auth-1 /nodejs/bin/node -e "require('fs').readFileSync('/run/secrets/jwt_private_key'); console.log('(llave leída)')"

echo
echo "=== Alertas de Falco"
sleep 4
docker compose logs falco --since "$SINCE" --no-log-prefix | grep "EntradasYa" || echo "(sin alertas: ¿está corriendo falco?)"
