// Shared by every page of the shop.
const CURRENCY = '$';
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const money = (n) => CURRENCY + Number(n).toFixed(2);

// ---------- login token ----------
// Kept in sessionStorage: it stays while you move between pages in this tab and is gone
// when the tab is closed.
let token = null;
try { token = sessionStorage.getItem('token'); } catch (e) { /* storage not available */ }

function saveToken(t) {
  token = t;
  try { t ? sessionStorage.setItem('token', t) : sessionStorage.removeItem('token'); } catch (e) { /* ignore */ }
}

let user = null;

// ---------- messages ----------
function say(text, ok = true) {
  const box = $('msg');
  box.textContent = text;
  box.className = ok ? 'ok' : 'bad';
  box.hidden = false;
}

let toastTimer;
function toast(text) {
  let t = $('toast');
  if (!t) {
    t = document.createElement('div');
    t.id = 'toast';
    t.setAttribute('role', 'status');
    document.body.appendChild(t);
  }
  t.textContent = text;
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.hidden = true; }, 2500);
}

// ---------- talking to the server ----------
// Sends a request. By default it uses the saved token; pass null to send no token.
async function api(method, path, body, useToken = token) {
  const headers = {};
  if (body !== undefined) headers['content-type'] = 'application/json';
  if (useToken) headers.Authorization = 'Bearer ' + useToken;
  const res = await fetch(path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  let data = null;
  try { data = await res.json(); } catch (e) { /* empty reply */ }
  return { status: res.status, ok: res.ok, data };
}
const errorText = (r) => `${r.status}: ${(r.data && r.data.error) || 'request failed'}`;
const friendly = (r) => (r.data && r.data.error) || `Something went wrong (${r.status})`;

// A call that needs a login. If the server answers 401 the session is over: go to the login page.
async function call(method, path, body) {
  const r = await api(method, path, body);
  if (r.status === 401 && token) {
    saveToken(null);
    location.replace('login.html?expired=1');
  }
  return r;
}

async function logout() {
  await api('POST', '/api/users/logout');
  saveToken(null);
  location.href = 'login.html?loggedout=1';
}

// ---------- pages that need a login ----------
const stop = () => new Promise(() => {}); // never finishes: used after a redirect so the page code stops

async function requireLogin(adminOnly = false, active = '') {
  if (!token) { location.replace('login.html'); return stop(); }
  const r = await api('GET', '/api/users/me');
  if (r.status === 401) { saveToken(null); location.replace('login.html?expired=1'); return stop(); }
  if (!r.ok) {
    document.body.innerHTML = '<p style="padding:16px">The shop is not reachable right now (' + esc(errorText(r)) + '). Please try again in a moment.</p>';
    return stop();
  }
  user = r.data;
  if (adminOnly && user.role !== 'admin') { location.replace('index.html'); return stop(); }
  buildHeader(active);
  $('app').hidden = false;
  return user;
}

function buildHeader(active) {
  const link = (href, label, key) => `<a href="${href}" class="${active === key ? 'active' : ''}">${label}</a>`;
  $('top').innerHTML = `
    <a class="logo" href="index.html">Shop</a>
    <nav>
      ${link('index.html', 'Shop', 'shop')}
      ${link('orders.html', user.role === 'admin' ? 'All orders' : 'My orders', 'orders')}
      ${user.role === 'admin' ? link('admin.html', 'Admin', 'admin') : ''}
    </nav>
    <div class="header-right">
      <a class="cart-link ${active === 'cart' ? 'active' : ''}" href="cart.html">Cart <span class="badge" id="cart-count" hidden>0</span></a>
      <span class="muted" id="who">${esc(user.name)}</span>
      <button id="btn-logout">Log out</button>
    </div>`;
  $('btn-logout').onclick = logout;
  updateCartBadge();
}

// Coming back with the Back button (for example after logging out): check the login again.
window.addEventListener('pageshow', (e) => { if (e.persisted && $('top')) location.reload(); });

// ---------- cart ----------
// The cart is kept in this browser (one cart per user): a list of { productId, quantity }.
const store = (() => {
  for (const k of ['localStorage', 'sessionStorage']) {
    try { const s = window[k]; s.setItem('_t', '1'); s.removeItem('_t'); return s; } catch (e) { /* try the next one */ }
  }
  return null;
})();
const cartKey = () => 'cart-' + (user ? user.id : 'guest');
function getCart() {
  try { return JSON.parse(store.getItem(cartKey())) || []; } catch (e) { return []; }
}
function setCart(items) {
  try { store.setItem(cartKey(), JSON.stringify(items)); } catch (e) { /* ignore */ }
  updateCartBadge();
}
function updateCartBadge() {
  const n = getCart().reduce((sum, l) => sum + l.quantity, 0);
  const b = $('cart-count');
  if (b) { b.textContent = n; b.hidden = n === 0; }
}

// ---------- how a product looks (there are no product photos, so each gets a colour and an icon) ----------
const ICONS = [
  [/headphone|earphone|earbud|audio/i, '\u{1F3A7}'],
  [/laptop|notebook|computer/i, '\u{1F4BB}'],
  [/phone|mobile/i, '\u{1F4F1}'],
  [/tablet|ipad/i, '\u{1F4F2}'],
  [/mouse/i, '\u{1F5B1}\u{FE0F}'],
  [/keyboard/i, '\u{2328}\u{FE0F}'],
  [/watch/i, '\u{231A}'],
  [/camera/i, '\u{1F4F7}'],
  [/monitor|screen|tv/i, '\u{1F5A5}\u{FE0F}'],
  [/speaker/i, '\u{1F50A}'],
  [/cable|charger|usb/i, '\u{1F50C}'],
];
function productIcon(name) {
  for (const [re, icon] of ICONS) if (re.test(name)) return icon;
  return '\u{1F6CD}\u{FE0F}';
}
function productHue(name) {
  let h = 0;
  for (const c of String(name)) h = (h * 31 + c.charCodeAt(0)) % 360;
  return h;
}
function thumb(p, extra = '') {
  return `<div class="thumb ${extra}" style="--h:${productHue(p.name)}" aria-hidden="true"><span>${productIcon(p.name)}</span></div>`;
}
function stockInfo(p) {
  if (p.stock <= 0) return { cls: 'out', text: 'Out of stock' };
  if (p.stock <= 5) return { cls: 'low', text: `Only ${p.stock} left` };
  return { cls: 'ok', text: 'In stock' };
}
