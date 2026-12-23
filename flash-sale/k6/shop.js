// Load for the flash-sale lab. One script, one phase per run:
//
//   PHASE=baseline  normal traffic only, DURATION_S long
//   PHASE=capacity  normal traffic mix, rate stepping up: CAP_START, +CAP_STEP every CAP_STEP_S, CAP_STEPS steps
//   PHASE=A         hot key + stampede: everyone opens the flash product's page
//   PHASE=B         pool exhaustion + scaling lag: mixed traffic big enough to make the HPA scale
//   PHASE=C         lock contention: everyone buys the flash product
//   PHASE=D         retry storm: mixed traffic; the runner slows the payment provider in the middle
//   PHASE=E         missing index / N+1: everyone opens "my orders"
//
// Normal (baseline) traffic keeps running underneath every spike, like a real shop.
// Open model (arrival rate): new requests keep arriving whether or not the old ones finished,
// which is how real users behave and what makes overload visible.
//
//   k6 run -e TARGETS=http://10.0.1.5:30080 -e PHASE=A -e SPIKE_RATE=300 shop.js
import http from 'k6/http';
import { sleep } from 'k6';
import { Counter } from 'k6/metrics';

const TARGETS = (__ENV.TARGETS || 'http://localhost:8080').split(',').map((s) => s.trim()).filter(Boolean);
const PHASE = __ENV.PHASE || 'baseline';
const RETRY = __ENV.RETRY || 'none';            // none | naive (immediate, 3x) | backoff (exp + jitter + budget)
const TIMEOUT = __ENV.CLIENT_TIMEOUT || '2s';   // a browser or mobile client gives up after this
const BASE_RATE = Number(__ENV.BASE_RATE || 40);
const SPIKE_RATE = Number(__ENV.SPIKE_RATE || 300);
const PRE = Number(__ENV.PRE_S || 30);
const RAMP = Number(__ENV.RAMP_S || 20);
const HOLD = Number(__ENV.HOLD_S || 180);
const POST = Number(__ENV.POST_S || 40);
const DURATION = PHASE === 'baseline' ? Number(__ENV.DURATION_S || 600) : PRE + RAMP + HOLD + RAMP + POST;
const MAX_VUS = Number(__ENV.MAX_VUS || 600);
const FLASH = 1;

const attempts = new Counter('shop_attempts');  // every HTTP attempt, retries included
const errors = new Counter('shop_errors');      // failed attempts, tagged with the reason
const retries = new Counter('shop_retries');

const CAP = {
  start: Number(__ENV.CAP_START || 60), step: Number(__ENV.CAP_STEP || 60),
  steps: Number(__ENV.CAP_STEPS || 10), stepS: Number(__ENV.CAP_STEP_S || 50),
};

const scenarios = PHASE === 'capacity' ? {} : {
  baseline: {
    executor: 'constant-arrival-rate',
    rate: BASE_RATE,
    timeUnit: '1s',
    duration: `${DURATION}s`,
    preAllocatedVUs: 40,
    maxVUs: 200,
    exec: 'baseline',
  },
};
if (PHASE === 'capacity') {
  // A staircase: 5 s to climb to the next rate, then hold it. The report reads latency at each step.
  const stages = [];
  for (let i = 0; i < CAP.steps; i++) {
    const r = CAP.start + i * CAP.step;
    stages.push({ duration: '5s', target: r }, { duration: `${CAP.stepS - 5}s`, target: r });
  }
  scenarios.capacity = {
    executor: 'ramping-arrival-rate', startRate: CAP.start, timeUnit: '1s',
    preAllocatedVUs: 100, maxVUs: MAX_VUS, stages, exec: 'baseline',
  };
} else if (PHASE !== 'baseline') {
  scenarios.spike = {
    executor: 'ramping-arrival-rate',
    startRate: 0,
    timeUnit: '1s',
    preAllocatedVUs: 100,
    maxVUs: MAX_VUS,
    stages: [
      { duration: `${PRE}s`, target: 0 },
      { duration: `${RAMP}s`, target: SPIKE_RATE },
      { duration: `${HOLD}s`, target: SPIKE_RATE },
      { duration: `${RAMP}s`, target: 0 },
      { duration: `${POST}s`, target: 0 },
    ],
    exec: `phase${PHASE}`,
  };
}

export const options = {
  scenarios,
  discardResponseBodies: true,
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
  // Keep the raw CSV small: only the tags the aggregator uses.
  systemTags: ['status', 'name', 'scenario', 'error_code', 'expected_response'],
};

// ---------------------------------------------------------------------------------------------
// Traffic shapes
// ---------------------------------------------------------------------------------------------

function pick(a) { return a[Math.floor(Math.random() * a.length)]; }
function target() { return pick(TARGETS); }
// Popular products get most views (roughly Zipf): half the views go to products 2..51.
function popularProduct() { return Math.random() < 0.5 ? 2 + Math.floor(Math.random() * 50) : 2 + Math.floor(Math.random() * 999); }
function customer() { return 1 + Math.floor(Math.random() * 50000); }

const checkoutOk = http.expectedStatuses(200, 409); // 409 = sold out: a correct answer, not a failure

function productPage(id) {
  return call('product', () => http.get(`${target()}/api/products/${id}`, { timeout: TIMEOUT, tags: { name: 'product' } }));
}
function listing() {
  const c = 1 + Math.floor(Math.random() * 20);
  const p = Math.floor(Math.random() * 3);
  return call('listing', () => http.get(`${target()}/api/products?category=${c}&page=${p}`, { timeout: TIMEOUT, tags: { name: 'listing' } }));
}
function checkout(productId) {
  const body = JSON.stringify({ productId, customerId: customer(), qty: 1 });
  return call('checkout', () => http.post(`${target()}/api/checkout`, body, {
    timeout: TIMEOUT, tags: { name: 'checkout' }, headers: { 'Content-Type': 'application/json' }, responseCallback: checkoutOk,
  }));
}
function orders() {
  return call('orders', () => http.get(`${target()}/api/orders?customerId=${customer()}`, { timeout: TIMEOUT, tags: { name: 'orders' } }));
}

export function baseline() {
  const r = Math.random();
  if (r < 0.6) productPage(popularProduct());
  else if (r < 0.85) listing();
  else checkout(popularProduct());
}

// A: the flash product's page, a few buyers (each purchase adds an entry to the recent-buyers list),
// plus some other popular pages.
export function phaseA() {
  const r = Math.random();
  if (r < 0.80) productPage(FLASH);
  else if (r < 0.85) checkout(FLASH);
  else productPage(popularProduct());
}

// B: a broad mix, enough CPU to trigger the HPA and enough checkouts to need DB connections.
export function phaseB() {
  const r = Math.random();
  if (r < 0.3) productPage(Math.random() < 0.5 ? FLASH : popularProduct());
  else if (r < 0.5) listing();
  else checkout(popularProduct());
}

// C: everyone buys the same product (the same row in Postgres).
export function phaseC() {
  checkout(FLASH);
}

// D: half browsing, half buying. The runner slows the payment provider for 60 s in the middle.
export function phaseD() {
  if (Math.random() < 0.5) productPage(popularProduct());
  else checkout(popularProduct());
}

// E: "where's my order?" after the sale.
export function phaseE() {
  orders();
}

// ---------------------------------------------------------------------------------------------
// Retries: the difference between scenario 7's two halves
// ---------------------------------------------------------------------------------------------

// Retry budget per VU: every success earns 0.1 retry tokens (max 10), every retry spends 1.
// So retries can never be more than ~10% extra load, however bad things get.
let tokens = 5;

function failed(res) {
  return res.status === 0 || res.status >= 500 || res.status === 429;
}

function reason(res) {
  if (res.status === 0) return res.error_code === 1050 ? 'client_timeout' : `conn_error_${res.error_code}`;
  return (res.headers && (res.headers['X-Error'] || res.headers['x-error'])) || `http_${res.status}`;
}

function call(name, doRequest) {
  let attempt = 0;
  for (;;) {
    const res = doRequest();
    attempts.add(1, { name });
    if (!failed(res)) {
      tokens = Math.min(10, tokens + 0.1);
      return res;
    }
    errors.add(1, { name, reason: reason(res) });
    if (RETRY === 'none') return res;
    if (RETRY === 'naive') {
      // What most clients do by default: try again right away, a few times.
      if (attempt >= 3) return res;
    } else {
      if (attempt >= 2 || tokens < 1) return res;
      tokens -= 1;
      const ra = Number((res.headers && (res.headers['Retry-After'] || res.headers['retry-after'])) || 0);
      const base = 0.2 * Math.pow(2, attempt);                       // 0.2 s, 0.4 s
      sleep(ra > 0 ? ra * (0.5 + Math.random()) : base / 2 + Math.random() * base); // full jitter
    }
    attempt += 1;
    retries.add(1, { name });
  }
}

export function handleSummary(data) {
  const out = { stdout: `phase ${PHASE}: ${JSON.stringify(data.metrics.http_reqs ? data.metrics.http_reqs.values : {})}\n` };
  if (__ENV.SUMMARY_FILE) out[__ENV.SUMMARY_FILE] = JSON.stringify(data, null, 1);
  return out;
}
