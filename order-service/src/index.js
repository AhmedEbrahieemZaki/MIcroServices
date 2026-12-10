// order-service: place, list and cancel orders. It takes stock from product-service.
const express = require('express');
const { Pool } = require('pg');

const PORT = process.env.PORT || 3003;
const PRODUCT_SERVICE_URL = process.env.PRODUCT_SERVICE_URL;
const INTERNAL_TOKEN = process.env.INTERNAL_TOKEN;

const pool = new Pool({ connectionString: process.env.DATABASE_URL });

const app = express();
app.use(express.json());
app.use((req, res, next) => {
  res.on('finish', () => console.log(`${req.method} ${req.originalUrl} -> ${res.statusCode}`));
  next();
});

const COLUMNS = 'id, user_id, status, total::float8 AS total, items, created_at';

// ---------- helpers ----------
// Calls product-service over the Docker network.
async function productCall(path, body) {
  const r = await fetch(PRODUCT_SERVICE_URL + path, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-internal-token': INTERNAL_TOKEN },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(5000),
  });
  const data = await r.json().catch(() => ({}));
  return { status: r.status, data };
}

// Gives the stock back. Used when an order fails or is cancelled.
async function releaseAll(items) {
  for (const it of items) {
    try {
      await productCall(`/internal/products/${it.productId}/release`, { quantity: it.quantity });
    } catch (e) {
      console.error(`could not release product ${it.productId}:`, e.message);
    }
  }
}

// Checks the request body and merges repeated products. Returns null if invalid.
function parseItems(input) {
  if (!Array.isArray(input) || input.length < 1 || input.length > 20) return null;
  const merged = new Map();
  for (const it of input) {
    if (!it || !Number.isInteger(it.productId) || it.productId < 1) return null;
    if (!Number.isInteger(it.quantity) || it.quantity < 1 || it.quantity > 100) return null;
    merged.set(it.productId, (merged.get(it.productId) || 0) + it.quantity);
  }
  return [...merged].map(([productId, quantity]) => ({ productId, quantity }));
}

// nginx put the user in these headers after checking the JWT.
function requireUser(req, res, next) {
  const id = parseInt(req.get('X-User-Id'), 10);
  if (!id) return res.status(401).json({ error: 'not logged in' });
  req.user = { id, role: req.get('X-User-Role') };
  next();
}

// ---------- routes ----------
app.post('/api/orders', requireUser, async (req, res) => {
  const items = parseItems(req.body && req.body.items);
  if (!items) {
    return res.status(400).json({ error: 'items must be a list of { productId, quantity } (1-20 items, quantity 1-100)' });
  }

  // Step 1: take the stock, one product at a time.
  const reserved = [];
  try {
    for (const it of items) {
      const r = await productCall(`/internal/products/${it.productId}/reserve`, { quantity: it.quantity });
      if (r.status !== 200) {
        await releaseAll(reserved); // undo what we already took
        const status = r.status === 404 || r.status === 409 ? r.status : 502;
        return res.status(status).json({ error: r.data.error || 'could not reserve stock', productId: it.productId });
      }
      reserved.push({ productId: it.productId, name: r.data.name, price: r.data.price, quantity: it.quantity });
    }
  } catch (e) {
    await releaseAll(reserved);
    return res.status(503).json({ error: 'product-service is not available' });
  }

  // Step 2: save the order. If saving fails, give the stock back.
  const total = Math.round(reserved.reduce((sum, i) => sum + i.price * i.quantity, 0) * 100) / 100;
  try {
    const { rows } = await pool.query(
      `INSERT INTO orders (user_id, total, items) VALUES ($1, $2, $3::jsonb) RETURNING ${COLUMNS}`,
      [req.user.id, total, JSON.stringify(reserved)]
    );
    res.status(201).json(rows[0]);
  } catch (e) {
    await releaseAll(reserved);
    throw e;
  }
});

// Users see their own orders. Admins see all orders.
app.get('/api/orders', requireUser, async (req, res) => {
  const { rows } =
    req.user.role === 'admin'
      ? await pool.query(`SELECT ${COLUMNS} FROM orders ORDER BY id DESC LIMIT 100`)
      : await pool.query(`SELECT ${COLUMNS} FROM orders WHERE user_id = $1 ORDER BY id DESC LIMIT 100`, [req.user.id]);
  res.json(rows);
});

// Finds an order the current user is allowed to see.
async function findOrder(req) {
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id < 1) return null;
  const { rows } = await pool.query(`SELECT ${COLUMNS} FROM orders WHERE id = $1`, [id]);
  const order = rows[0];
  if (!order) return null;
  if (req.user.role !== 'admin' && order.user_id !== req.user.id) return null;
  return order;
}

app.get('/api/orders/:id', requireUser, async (req, res) => {
  const order = await findOrder(req);
  if (!order) return res.status(404).json({ error: 'order not found' });
  res.json(order);
});

app.post('/api/orders/:id/cancel', requireUser, async (req, res) => {
  const order = await findOrder(req);
  if (!order) return res.status(404).json({ error: 'order not found' });

  // The status check inside the UPDATE makes sure the stock is given back only once.
  const { rows } = await pool.query(
    `UPDATE orders SET status = 'cancelled' WHERE id = $1 AND status = 'created' RETURNING ${COLUMNS}`,
    [order.id]
  );
  if (!rows[0]) return res.status(409).json({ error: `order is already ${order.status}` });

  await releaseAll(rows[0].items);
  res.json(rows[0]);
});

app.get('/health', async (req, res) => {
  await pool.query('SELECT 1');
  res.json({ status: 'ok', service: 'order-service' });
});

app.use((req, res) => res.status(404).json({ error: 'not found' }));
app.use((err, req, res, next) => {
  if (err.type === 'entity.parse.failed') return res.status(400).json({ error: 'invalid JSON' });
  console.error(err);
  res.status(500).json({ error: 'internal error' });
});

// ---------- startup ----------
async function retry(fn, tries = 20) {
  for (let i = 1; ; i++) {
    try {
      return await fn();
    } catch (e) {
      if (i >= tries) throw e;
      console.log(`waiting for the database (${i}/${tries}): ${e.message}`);
      await new Promise((r) => setTimeout(r, 1000));
    }
  }
}

async function start() {
  await retry(() => pool.query('SELECT 1'));
  await pool.query(`
    CREATE TABLE IF NOT EXISTS orders (
      id SERIAL PRIMARY KEY,
      user_id INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'created',
      total NUMERIC(10,2) NOT NULL,
      items JSONB NOT NULL,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )`);
  app.listen(PORT, () => console.log(`order-service listening on ${PORT}`));
}

start().catch((e) => {
  console.error('startup failed:', e);
  process.exit(1);
});
