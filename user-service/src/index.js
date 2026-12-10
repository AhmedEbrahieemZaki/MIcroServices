// user-service: register, login, logout, profile, and the JWT check that nginx calls.
const express = require('express');
const { Pool } = require('pg');
const Redis = require('ioredis');
const bcrypt = require('bcryptjs');
const jwt = require('jsonwebtoken');
const { randomUUID } = require('crypto');

const PORT = process.env.PORT || 3001;
const JWT_SECRET = process.env.JWT_SECRET;
// How long a token is valid: "30s", "15m", "1h", "7d" ... (a plain number means seconds).
const rawExpiry = process.env.JWT_EXPIRES_IN || '1h';
const JWT_EXPIRES_IN = Number.isNaN(Number(rawExpiry)) ? rawExpiry : Number(rawExpiry);
if (!JWT_SECRET) {
  console.error('JWT_SECRET is required');
  process.exit(1);
}

const pool = new Pool({ connectionString: process.env.DATABASE_URL });
const redis = new Redis(process.env.REDIS_URL);
redis.on('error', (e) => console.error('redis error:', e.message));

const app = express();
app.use(express.json());
app.use((req, res, next) => {
  res.on('finish', () => console.log(`${req.method} ${req.originalUrl} -> ${res.statusCode}`));
  next();
});

// ---------- helpers ----------
const publicUser = (u) => ({ id: u.id, email: u.email, name: u.name, role: u.role });

function readToken(req) {
  const header = req.get('Authorization') || '';
  return header.startsWith('Bearer ') ? header.slice(7) : null;
}

// Returns the token payload if the signature and expiry are valid, otherwise null.
function decodeToken(token) {
  if (!token) return null;
  try {
    return jwt.verify(token, JWT_SECRET, { algorithms: ['HS256'] });
  } catch (e) {
    return null;
  }
}

// Routes that can be used without a token.
function isPublic(method, path) {
  if (method === 'POST' && (path === '/api/users/register' || path === '/api/users/login')) return true;
  if (method === 'GET' && /^\/api\/products(\/\d+)?\/?$/.test(path)) return true;
  return false;
}

// ---------- called by nginx before every /api request ----------
// 200 = let the request through (with X-User-Id / X-User-Role if there is a valid token)
// 401 = nginx answers the client with 401
app.all('/auth/verify', async (req, res) => {
  const method = req.get('X-Original-Method') || '';
  const path = (req.get('X-Original-URI') || '').split('?')[0];

  const payload = decodeToken(readToken(req));
  let user = null;
  if (payload) {
    const revoked = await redis.exists('revoked:' + payload.jti);
    if (!revoked) user = { id: payload.sub, role: payload.role };
  }

  if (user) {
    res.set('X-User-Id', String(user.id));
    res.set('X-User-Role', user.role);
    return res.status(200).end();
  }
  if (isPublic(method, path)) return res.status(200).end();
  return res.status(401).json({ error: 'missing or invalid token' });
});

// ---------- public routes ----------
app.post('/api/users/register', async (req, res) => {
  const { email, password, name } = req.body || {};
  if (typeof email !== 'string' || !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) {
    return res.status(400).json({ error: 'a valid email is required' });
  }
  if (typeof password !== 'string' || password.length < 6) {
    return res.status(400).json({ error: 'password must be at least 6 characters' });
  }
  if (typeof name !== 'string' || !name.trim()) {
    return res.status(400).json({ error: 'name is required' });
  }

  const hash = await bcrypt.hash(password, 10);
  try {
    const { rows } = await pool.query(
      'INSERT INTO users (email, password_hash, name) VALUES ($1, $2, $3) RETURNING id, email, name, role',
      [email.toLowerCase(), hash, name.trim()]
    );
    res.status(201).json(rows[0]);
  } catch (e) {
    if (e.code === '23505') return res.status(409).json({ error: 'email is already registered' });
    throw e;
  }
});

app.post('/api/users/login', async (req, res) => {
  const { email, password } = req.body || {};
  if (typeof email !== 'string' || typeof password !== 'string') {
    return res.status(400).json({ error: 'email and password are required' });
  }
  const { rows } = await pool.query(
    'SELECT id, email, name, role, password_hash FROM users WHERE email = $1',
    [email.toLowerCase()]
  );
  const user = rows[0];
  const ok = user && (await bcrypt.compare(password, user.password_hash));
  if (!ok) return res.status(401).json({ error: 'wrong email or password' });

  // The token carries the user id (sub), the role and a unique id (jti) used for logout.
  const token = jwt.sign({ role: user.role }, JWT_SECRET, {
    subject: String(user.id),
    expiresIn: JWT_EXPIRES_IN,
    jwtid: randomUUID(),
  });
  res.json({ token, user: publicUser(user) });
});

// ---------- routes that need a token (nginx already checked it) ----------
app.post('/api/users/logout', async (req, res) => {
  const payload = decodeToken(readToken(req));
  if (!payload) return res.status(401).json({ error: 'missing or invalid token' });
  // Remember the token id until the token would have expired anyway.
  const secondsLeft = Math.max(1, payload.exp - Math.floor(Date.now() / 1000));
  await redis.set('revoked:' + payload.jti, '1', 'EX', secondsLeft);
  res.json({ message: 'logged out' });
});

app.get('/api/users/me', async (req, res) => {
  const id = parseInt(req.get('X-User-Id'), 10);
  if (!id) return res.status(401).json({ error: 'not logged in' });
  const { rows } = await pool.query(
    'SELECT id, email, name, role, created_at FROM users WHERE id = $1',
    [id]
  );
  if (!rows[0]) return res.status(404).json({ error: 'user not found' });
  res.json(rows[0]);
});

app.get('/api/users', async (req, res) => {
  if (req.get('X-User-Role') !== 'admin') return res.status(403).json({ error: 'admins only' });
  const { rows } = await pool.query('SELECT id, email, name, role, created_at FROM users ORDER BY id');
  res.json(rows);
});

app.get('/health', async (req, res) => {
  await pool.query('SELECT 1');
  await redis.ping();
  res.json({ status: 'ok', service: 'user-service' });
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
    CREATE TABLE IF NOT EXISTS users (
      id SERIAL PRIMARY KEY,
      email TEXT NOT NULL UNIQUE,
      password_hash TEXT NOT NULL,
      name TEXT NOT NULL,
      role TEXT NOT NULL DEFAULT 'user',
      created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    )`);

  // Create the admin account the first time.
  if (process.env.ADMIN_EMAIL && process.env.ADMIN_PASSWORD) {
    const hash = await bcrypt.hash(process.env.ADMIN_PASSWORD, 10);
    await pool.query(
      "INSERT INTO users (email, password_hash, name, role) VALUES ($1, $2, 'Admin', 'admin') ON CONFLICT (email) DO NOTHING",
      [process.env.ADMIN_EMAIL.toLowerCase(), hash]
    );
  }
  app.listen(PORT, () => console.log(`user-service listening on ${PORT}`));
}

start().catch((e) => {
  console.error('startup failed:', e);
  process.exit(1);
});
