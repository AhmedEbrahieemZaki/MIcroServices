// product-service: product catalogue, Redis cache, and stock reservation for orders.
const express = require('express');
const { Pool } = require('pg');
const Redis = require('ioredis');

const PORT = process.env.PORT || 3002;
const INTERNAL_TOKEN = process.env.INTERNAL_TOKEN;

const pool = new Pool({ connectionString: process.env.DATABASE_URL });
const redis = new Redis(process.env.REDIS_URL);
redis.on('error', (e) => console.error('redis error:', e.message));

const app = express();
app.use(express.json());
app.use((req, res, next) => {
  res.on('finish', () => console.log(`${req.method} ${req.originalUrl} -> ${res.statusCode}`));
  next();
});

const COLUMNS = 'id, name, description, price::float8 AS price, stock';

// ---------- helpers ----------
const toId = (value) => {
  const n = Number(value);
  return Number.isInteger(n) && n > 0 ? n : null;
};

// Cache-aside: try Redis first, otherwise load from Postgres and store the result for 60 seconds.
async function cached(key, res, load) {
  try {
    const hit = await redis.get(key);
    if (hit) {
      res.set('X-Cache', 'HIT');
      return JSON.parse(hit);
    }
  } catch (e) {
    // If Redis is down we simply read from the database.
  }
  const value = await load();
  res.set('X-Cache', 'MISS');
  if (value) redis.set(key, JSON.stringify(value), 'EX', 60).catch(() => {});
  return value;
}

// Called after every change so nobody reads old data.
async function clearCache(id) {
  try {
    await redis.del('products:all', 'product:' + id);
  } catch (e) {
    // ignore
  }
}

function requireAdmin(req, res, next) {
  if (req.get('X-User-Role') !== 'admin') return res.status(403).json({ error: 'admins only' });
  next();
}

// Only other services (order-service) may call /internal routes.
function requireInternal(req, res, next) {
  if (!INTERNAL_TOKEN || req.get('X-Internal-Token') !== INTERNAL_TOKEN) {
    return res.status(403).json({ error: 'internal use only' });
  }
  next();
}

// ---------- public routes ----------
app.get('/api/products', async (req, res) => {
  const products = await cached('products:all', res, async () => {
    const { rows } = await pool.query(`SELECT ${COLUMNS} FROM products ORDER BY id`);
    return rows;
  });
  res.json(products);
});

app.get('/api/products/:id', async (req, res) => {
  const id = toId(req.params.id);
  if (!id) return res.status(400).json({ error: 'invalid product id' });
  const product = await cached('product:' + id, res, async () => {
    const { rows } = await pool.query(`SELECT ${COLUMNS} FROM products WHERE id = $1`, [id]);
    return rows[0] || null;
  });
  if (!product) return res.status(404).json({ error: 'product not found' });
  res.json(product);
});

// ---------- admin routes ----------
app.post('/api/products', requireAdmin, async (req, res) => {
  const { name, description = '', price, stock } = req.body || {};
  if (typeof name !== 'string' || !name.trim()) return res.status(400).json({ error: 'name is required' });
  if (typeof price !== 'number' || !(price >= 0)) return res.status(400).json({ error: 'price must be a number >= 0' });
  if (!Number.isInteger(stock) || stock < 0) return res.status(400).json({ error: 'stock must be a whole number >= 0' });

  const { rows } = await pool.query(
    `INSERT INTO products (name, description, price, stock) VALUES ($1, $2, $3, $4) RETURNING ${COLUMNS}`,
    [name.trim(), String(description), price, stock]
  );
  await clearCache(rows[0].id);
  res.status(201).json(rows[0]);
});

app.patch('/api/products/:id', requireAdmin, async (req, res) => {
  const id = toId(req.params.id);
  if (!id) return res.status(400).json({ error: 'invalid product id' });
  const { name, description, price, stock } = req.body || {};
  if (name !== undefined && (typeof name !== 'string' || !name.trim())) return res.status(400).json({ error: 'invalid name' });
  if (price !== undefined && (typeof price !== 'number' || !(price >= 0))) return res.status(400).json({ error: 'invalid price' });
  if (stock !== undefined && (!Number.isInteger(stock) || stock < 0)) return res.status(400).json({ error: 'invalid stock' });

  // COALESCE keeps the old value for fields that were not sent.
  const { rows } = await pool.query(
    `UPDATE products SET
       name = COALESCE($2, name),
       description = COALESCE($3, description),
       price = COALESCE($4, price),
       stock = COALESCE($5, stock),
       updated_at = now()
     WHERE id = $1
     RETURNING ${COLUMNS}`,
    [id, name === undefined ? null : name.trim(), description === undefined ? null : String(description), price ?? null, stock ?? null]
  );
  if (!rows[0]) return res.status(404).json({ error: 'product not found' });
  await clearCache(id);
  res.json(rows[0]);
});

app.delete('/api/products/:id', requireAdmin, async (req, res) => {
  const id = toId(req.params.id);
  if (!id) return res.status(400).json({ error: 'invalid product id' });
  const { rows } = await pool.query('DELETE FROM products WHERE id = $1 RETURNING id', [id]);
  if (!rows[0]) return res.status(404).json({ error: 'product not found' });
  await clearCache(id);
  res.status(204).end();
});

// ---------- internal routes (used by order-service) ----------
// Takes stock in ONE statement, so two orders can never take the same last item.
app.post('/internal/products/:id/reserve', requireInternal, async (req, res) => {
  const id = toId(req.params.id);
  const quantity = req.body && req.body.quantity;
  if (!id || !Number.isInteger(quantity) || quantity < 1) return res.status(400).json({ error: 'invalid request' });

  const { rows } = await pool.query(
    'UPDATE products SET stock = stock - $2, updated_at = now() WHERE id = $1 AND stock >= $2 RETURNING id, name, price::float8 AS price, stock',
    [id, quantity]
  );
  if (rows[0]) {
    await clearCache(id);
    return res.json(rows[0]);
  }
  const found = await pool.query('SELECT stock FROM products WHERE id = $1', [id]);
  if (!found.rows[0]) return res.status(404).json({ error: 'product not found' });
  res.status(409).json({ error: 'not enough stock', available: found.rows[0].stock });
});

// Gives stock back (cancelled order, or an order that failed half way).
app.post('/internal/products/:id/release', requireInternal, async (req, res) => {
  const id = toId(req.params.id);
  const quantity = req.body && req.body.quantity;
  if (!id || !Number.isInteger(quantity) || quantity < 1) return res.status(400).json({ error: 'invalid request' });

  const { rows } = await pool.query(
    'UPDATE products SET stock = stock + $2, updated_at = now() WHERE id = $1 RETURNING id, stock',
    [id, quantity]
  );
  if (!rows[0]) return res.status(404).json({ error: 'product not found' });
  await clearCache(id);
  res.json(rows[0]);
});

app.get('/health', async (req, res) => {
  await pool.query('SELECT 1');
  await redis.ping();
  res.json({ status: 'ok', service: 'product-service' });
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
    CREATE TABLE IF NOT EXISTS products (
      id SERIAL PRIMARY KEY,
      name TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      price NUMERIC(10,2) NOT NULL CHECK (price >= 0),
      stock INTEGER NOT NULL CHECK (stock >= 0),
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )`);

  // A few demo products the first time.
  const existing = await pool.query('SELECT id FROM products LIMIT 1');
  if (!existing.rows.length) {
    await pool.query(`
      INSERT INTO products (name, description, price, stock) VALUES
        ('Laptop', '14 inch laptop', 899.99, 10),
        ('Phone', 'Smartphone 128 GB', 499.50, 25),
        ('Headphones', 'Wireless headphones', 59.90, 50)`);
  }
  app.listen(PORT, () => console.log(`product-service listening on ${PORT}`));
}

start().catch((e) => {
  console.error('startup failed:', e);
  process.exit(1);
});
