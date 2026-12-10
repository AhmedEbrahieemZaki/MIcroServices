# Architecture

This page explains how the pieces work together and why they are built this way. For the routes themselves see [API.md](API.md).

## Components

| Part | Port | Job | Data |
|---|---|---|---|
| **nginx** | 8080 on your computer (80 inside) | The only public entry. Rate limit, JWT check, routing, serves the web pages | none |
| **user-service** | 3001 | Register, login, logout, `/me`, user list. Issues and verifies JWTs | Postgres `users_db`, Redis `revoked:*` |
| **product-service** | 3002 | Product list and details, admin changes, stock reservation for orders | Postgres `products_db`, Redis `products:all` and `product:<id>` |
| **order-service** | 3003 | Place, list, read and cancel orders. Asks product-service for stock | Postgres `orders_db` |
| **Postgres 16** | 5432 (internal) | One container, one database per service. `db/init.sql` creates them | volume `pgdata` |
| **Redis 7** | 6379 (internal) | Product cache and the list of logged-out tokens | volume `redisdata` |

Only nginx publishes a port. A service never talks to another service's database: order-service reaches product data only through product-service.

## How a request is checked

Every `/api/*` call goes through the same steps in nginx before a service sees it.

```mermaid
sequenceDiagram
  autonumber
  participant C as Client
  participant N as nginx
  participant U as user-service
  participant R as Redis
  participant S as Target service

  C->>N: GET /api/orders (Authorization: Bearer token)
  N->>N: limit_req: more than 100 per minute from this IP?
  alt over the limit
    N-->>C: 429 too many requests
  end
  N->>U: auth_request to /auth/verify (token only, no body)
  U->>U: check signature (HS256 only) and expiry
  U->>R: is revoked:<jti> set?
  R-->>U: no
  U-->>N: 200 with X-User-Id and X-User-Role
  N->>S: forward the call and set X-User-Id, X-User-Role
  S-->>C: answer
```

- **Order of checks:** the rate limit comes first, then the token, then the route. An attacker who guesses tokens still hits the rate limit.
- **Public routes** (register, login, `GET /api/products` and `GET /api/products/<digits>`) skip the "must be logged in" rule. If a token is sent anyway and it is bad, it is treated as "not logged in" and the call still works.
- **No spoofing:** services trust `X-User-Id` and `X-User-Role` only because nginx always overwrites them with the values from the verified token. Whatever the client sends in those headers is dropped.
- **Hidden routes:** `/auth/verify`, `/_auth` and `/internal/*` answer `404` from outside. The internal routes also need the `X-Internal-Token` header, so only a service that knows `INTERNAL_TOKEN` can call them.

## The token

- HS256 JWT with `sub` (user id), `role`, `jti` (random id), `iat` and `exp`.
- Only `HS256` is accepted, so tokens with another algorithm, or with `alg: none`, are refused.
- `JWT_EXPIRES_IN` sets the lifetime (default `1h`).
- **Logout:** the service stores `revoked:<jti>` in Redis with a time-to-live equal to the rest of the token's life. After that every check of this token fails, and Redis forgets the entry by itself when the token would have expired anyway.
- **A stateless check with one exception:** apart from the logout list, a token is checked by its signature alone, with no database call. That keeps the gateway check fast.

## Placing an order

```mermaid
sequenceDiagram
  autonumber
  participant C as Client
  participant O as order-service
  participant P as product-service
  participant DB as Postgres orders_db
  participant R as Redis

  C->>O: POST /api/orders { items }
  O->>O: validate (1-20 items, quantity 1-100, merge duplicates)
  loop each item
    O->>P: POST /internal/products/:id/reserve (X-Internal-Token)
    P->>P: UPDATE stock = stock - n WHERE stock >= n
    P->>R: delete products:all and product:<id>
    P-->>O: 200 name and price, or 404 / 409
  end
  alt an item fails
    O->>P: release what was already reserved
    O-->>C: 404 / 409 (with productId)
  else all reserved
    O->>DB: INSERT order with the prices copied at this moment
    O-->>C: 201 order
  end
```

- **Atomic stock:** `UPDATE ... WHERE stock >= n` takes the stock and checks it in one statement, so two customers can never buy the last item twice.
- **All or nothing:** if any item fails, or saving the order fails, everything already reserved is released.
- **Cancel:** `UPDATE orders SET status = 'cancelled' WHERE id = $1 AND status = 'created'` runs first. Only the call that really changes the row returns the stock, so a double click or two parallel cancels return it once.
- **Visibility:** a customer sees only their own orders. Another customer's order id answers `404`, the same as an id that does not exist.

## Redis

| Key | Written by | Lifetime | Purpose |
|---|---|---|---|
| `products:all` | product-service | 60 s | Cached product list |
| `product:<id>` | product-service | 60 s | One cached product |
| `revoked:<jti>` | user-service | rest of the token's life | Logged-out tokens |

- **Cache-aside:** read Redis first, otherwise read Postgres and store the result for 60 seconds. The `X-Cache` header shows `HIT` or `MISS`. A missing product (`404`) is never cached.
- **Invalidation:** every admin create, update and delete, and every stock reservation or release (new order, cancelled order), deletes the affected keys. Nobody sees old stock for 60 seconds.
- **Redis problems:** if the cache fails, product reads fall back to Postgres. The logout check is different: user-service cannot tell whether a token was logged out without Redis, so it refuses tokens instead of letting them through (it fails closed).

## Rate limiting

```nginx
limit_req_zone $binary_remote_addr zone=per_ip:10m rate=100r/m;
limit_req zone=per_ip burst=100 nodelay;     # in /api/users, /api/products, /api/orders
```

- One counter per client IP (`$binary_remote_addr`), shared by the three API prefixes.
- `rate=100r/m` refills one request every 0.6 seconds. `burst=100 nodelay` lets 100 extra requests through at once, so about 101 quick requests pass and the next ones answer `429`. After that, one request is allowed every 0.6 seconds. A minute without requests restores the full burst.
- The `429` answer is JSON and does not reach any service.
- Web pages, `/health` and unknown `/api/...` routes are not limited.
- nginx counts the address of the connection. Clients behind the same NAT or reverse proxy share one counter. Behind a proxy you would add nginx's `real_ip` settings.

## Database

Each service creates its own table on start (`CREATE TABLE IF NOT EXISTS`).

| Service | Table | Main columns |
|---|---|---|
| user-service | `users` | `id`, `email` (unique), `password_hash` (bcrypt), `name`, `role`, `created_at` |
| product-service | `products` | `id`, `name`, `description`, `price` (check >= 0), `stock` (check >= 0), `created_at`, `updated_at` |
| order-service | `orders` | `id`, `user_id`, `status`, `total`, `items` (JSONB copy of name, price, quantity, productId), `created_at` |

`orders.user_id` is not a foreign key because the users live in another service's database. Items are stored as a copy so an order keeps its prices even if the product changes later.
The first admin is created on start from `ADMIN_EMAIL` and `ADMIN_PASSWORD` (only if that email does not exist yet). `db/init.sql` runs only when the Postgres volume is empty.

## Startup

Compose starts the parts in order with health checks: Postgres and Redis first, then user-service and product-service, then order-service (which waits for product-service), and nginx last. `docker compose up -d --wait` returns when everything is healthy. The services retry the database connection for a short time, so a slow Postgres does not crash them.

## Front end

Plain HTML, CSS and JavaScript in `web/`, served by nginx. There is no build step and no framework.

- `app.js` holds the shared helpers: API calls, login guard, header, cart, product icons.
- The token is kept in `sessionStorage` (one tab) and the cart in `localStorage`, per user.
- A `401` answer sends the user back to the login page. Admin pages check the role in the browser and the server checks it again on every call, so hiding a page is never the only protection.
- There are no product photos. Each product gets a colour from its name and an icon.

## Known limits

- One Postgres and one Redis instance, no replication.
- HS256 uses one shared secret. A key pair (RS256) would let other services verify tokens without being able to create them.
- No HTTPS inside this repo. Put a TLS terminator in front of nginx for real use.
- No payment, shipping, refresh tokens, password reset or email confirmation.
- Product reads are public by design (a shop window). To lock them, remove them from the public routes in `user-service/src/index.js` and update the tests.
