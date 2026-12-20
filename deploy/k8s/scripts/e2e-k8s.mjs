#!/usr/bin/env node
// Prueba de punta a punta de EntradasYa en Kubernetes, SOLO por la URL pública (P6 · F4).
//
// Todo pasa por el Service LoadBalancer de web (Nginx), igual que un usuario real:
//   gateway (/health, SPA, /internal y payments bloqueados) -> login de cliente y portero
//   -> catálogo -> compra aprobada (orders -> events, payments, tickets, notification)
//   -> reintento idempotente -> mis entradas -> PDF -> check-in -> check-in repetido (409)
//
// El correo de compra sale por Gmail SMTP: no hay Mailpit que consultar. Para recibirlo en
// una bandeja real, pasa E2E_EMAIL (se registra como cliente con DEMO_PASSWORD, o inicia
// sesión si ya existe). Sin E2E_EMAIL compra cliente@demo.bo, que no es un buzón real.
//
// Uso (Node 18+, sin dependencias):
//   node deploy/k8s/scripts/e2e-k8s.mjs [BASE_URL]
//   BASE_URL      por defecto http://localhost (Docker Desktop). En EKS: http://<DNS-del-ELB>
//   DEMO_PASSWORD por defecto la de deploy/.env (la crea scripts/cargar-datos-demo.sh)
//   E2E_EMAIL     opcional: tu correo real para recibir el correo de la compra
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const BASE = (process.argv[2] ?? process.env.BASE_URL ?? 'http://localhost').replace(/\/+$/, '');
const ENV_FILE = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '.env');

function demoPassword() {
  if (process.env.DEMO_PASSWORD) return process.env.DEMO_PASSWORD;
  try {
    const line = readFileSync(ENV_FILE, 'utf8').split(/\r?\n/).findLast((l) => l.startsWith('DEMO_PASSWORD='));
    if (line) return line.slice('DEMO_PASSWORD='.length);
  } catch { /* sin deploy/.env */ }
  console.error('✗ Falta DEMO_PASSWORD (entorno o deploy/.env). Corre antes scripts/cargar-datos-demo.sh');
  process.exit(1);
}
const password = demoPassword();
const realEmail = process.env.E2E_EMAIL?.trim().toLowerCase();

let step = 0;
const ok = (msg) => console.log(`✓ ${String(++step).padStart(2)}. ${msg}`);
class Falla extends Error {}
const check = (cond, msg) => { if (!cond) throw new Falla(msg); };

/** fetch contra el gateway; devuelve { status, headers, body } sin lanzar por códigos HTTP. */
async function call(path, { method = 'GET', token, body, headers = {} } = {}) {
  const res = await fetch(BASE + path, {
    method,
    headers: {
      Accept: 'application/json',
      ...(body ? { 'Content-Type': 'application/json' } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...headers,
    },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(130_000),
  });
  const type = res.headers.get('content-type') ?? '';
  const data = type.includes('json') ? await res.json() : Buffer.from(await res.arrayBuffer());
  return { status: res.status, headers: res.headers, body: data };
}
const expect = async (path, status, opts) => {
  const r = await call(path, opts);
  const detail = Buffer.isBuffer(r.body) ? `${r.body.length} bytes` : JSON.stringify(r.body).slice(0, 200);
  check(r.status === status, `${opts?.method ?? 'GET'} ${path} -> HTTP ${r.status} (se esperaba ${status}): ${detail}`);
  return r.body;
};

async function login(email) {
  const { token, user } = await expect('/api/auth/login', 200, { method: 'POST', body: { email, password } });
  check(token && user?.role, `login ${email} sin token o sin rol`);
  return { token, user };
}

async function cuentaReal(email) {
  const r = await call('/api/auth/register', { method: 'POST', body: { name: 'Prueba E2E', email, password } });
  if (r.status === 201) return { ...r.body, nueva: true };
  check(r.status === 409, `registro ${email} -> HTTP ${r.status}: ${JSON.stringify(r.body)}`);
  return { ...(await login(email)), nueva: false };
}

try {
  console.log(`EntradasYa E2E · ${BASE}\n`);

  // --- Gateway: superficie pública -----------------------------------------------------
  const health = await expect('/health', 200);
  check(health.service === 'web', '/health no lo responde web');
  ok('gateway /health');
  const spa = await call('/eventos');
  check(spa.status === 200 && (spa.headers.get('content-type') ?? '').includes('text/html'), 'la SPA no responde en /eventos');
  ok('SPA servida por Nginx (fallback a index.html)');
  for (const path of ['/internal/tickets/issue', '/api/payments', '/api/notifications']) {
    const r = await call(path);
    check(r.status === 404, `${path} debería estar bloqueado (404) y dio ${r.status}`);
  }
  ok('/internal, payments y notification NO se exponen (404)');

  // --- Cuentas -------------------------------------------------------------------------
  const customer = realEmail ? await cuentaReal(realEmail) : await login('cliente@demo.bo');
  check(customer.user.role === 'customer', `el comprador tiene rol ${customer.user.role}, no customer`);
  ok(`login cliente ${customer.user.email}${customer.nueva ? ' (cuenta nueva)' : ''}`);
  const doorman = await login('portero@demo.bo');
  check(doorman.user.role === 'doorman', 'portero@demo.bo no tiene rol doorman');
  ok('login portero');
  const bad = await call('/api/auth/login', { method: 'POST', body: { email: 'cliente@demo.bo', password: `${password}x` } });
  check(bad.status === 401, `contraseña incorrecta debería dar 401 y dio ${bad.status}`);
  ok('contraseña incorrecta rechazada (401)');

  // --- Catálogo ------------------------------------------------------------------------
  const { items: events } = await expect('/api/events', 200);
  check(Array.isArray(events) && events.length > 0, 'catálogo vacío: corre scripts/cargar-datos-demo.sh');
  let event; let sector;
  for (const e of events) {
    const detail = e.sectors ? e : await expect(`/api/events/${e.id}`, 200);
    sector = (detail.sectors ?? []).find((s) => (s.available ?? s.capacity) > 0);
    if (sector) { event = detail; break; }
  }
  check(event && sector, 'ningún evento publicado tiene cupo');
  ok(`catálogo: ${events.length} eventos · compra en "${event.title}" / ${sector.name}`);

  // --- Compra (orders -> events, payments, tickets, notification) ----------------------
  const key = randomUUID();
  const purchase = {
    method: 'POST', token: customer.token, headers: { 'Idempotency-Key': key },
    body: { eventId: event.id, sectorId: sector.id, quantity: 1, payment: { method: 'demo_card', last4: '1111' } },
  };
  const created = await expect('/api/orders', 201, purchase);
  const order = created.data;
  check(order?.status === 'paid', `la orden quedó en "${order?.status}", se esperaba "paid": ${created.message}`);
  ok(`orden ${order.id} pagada`);
  const again = await expect('/api/orders', 200, purchase);
  check(again.data?.id === order.id, 'el reintento con la misma Idempotency-Key creó otra orden');
  ok('reintento idempotente: misma orden, sin cobrar dos veces');

  // --- Entradas ------------------------------------------------------------------------
  const { items: tickets } = await expect(`/api/tickets/me?orderId=${order.id}`, 200, { token: customer.token });
  const ticket = tickets?.find((t) => t.orderId === order.id);
  check(ticket?.code, 'la orden pagada no tiene entrada emitida');
  ok(`entrada emitida (${tickets.length} en la orden)`);
  const pdf = await expect(`/api/tickets/${ticket.id}/pdf`, 200, { token: customer.token });
  check(Buffer.isBuffer(pdf) && pdf.subarray(0, 4).toString() === '%PDF', 'la descarga no es un PDF');
  ok(`PDF descargado (${pdf.length} bytes)`);

  // --- Check-in en la puerta -----------------------------------------------------------
  const first = await expect('/api/checkin', 201, { method: 'POST', token: doorman.token, body: { code: ticket.code, eventId: event.id } });
  ok(`check-in autorizado (asistentes en el evento: ${first.eventCount})`);
  const second = await call('/api/checkin', { method: 'POST', token: doorman.token, body: { code: ticket.code, eventId: event.id } });
  check(second.status === 409 && second.body?.error?.code === 'ALREADY_USED', `el check-in repetido dio ${second.status}, se esperaba 409 ALREADY_USED`);
  ok('check-in repetido rechazado (409 ALREADY_USED)');
  const forbidden = await call('/api/checkin', { method: 'POST', token: customer.token, body: { code: ticket.code, eventId: event.id } });
  check(forbidden.status === 403, `un cliente no debería poder hacer check-in (dio ${forbidden.status})`);
  ok('un cliente no puede hacer check-in (403)');

  console.log(`\nE2E OK · ${step} pasos`);
  console.log(realEmail
    ? `→ Revisa la bandeja de ${realEmail}: debe llegar el correo de la orden ${order.id} con enlace a ${BASE}`
    : '→ Correo: compraste como cliente@demo.bo (no es buzón real). Usa E2E_EMAIL=tu@correo para verlo en Gmail.');
} catch (error) {
  console.error(`\n✗ ${String(step + 1).padStart(2)}. ${error instanceof Falla ? error.message : error.stack ?? error}`);
  if (!(error instanceof Falla) && error?.cause?.code) console.error(`  (¿${BASE} es accesible? ${error.cause.code})`);
  process.exit(1);
}
