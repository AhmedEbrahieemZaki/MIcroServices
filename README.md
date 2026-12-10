# Microservices Shop

[![CI](https://github.com/AhmedEbrahieemZaki/microservices/actions/workflows/ci.yml/badge.svg)](https://github.com/AhmedEbrahieemZaki/microservices/actions/workflows/ci.yml)
![Node.js](https://img.shields.io/badge/Node.js-22-339933?logo=nodedotjs&logoColor=white)
![Express](https://img.shields.io/badge/Express-5-000000?logo=express&logoColor=white)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16-4169E1?logo=postgresql&logoColor=white)
![Redis](https://img.shields.io/badge/Redis-7-DC382D?logo=redis&logoColor=white)
![nginx](https://img.shields.io/badge/nginx-gateway-009639?logo=nginx&logoColor=white)
![Docker Compose](https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white)

An online shop built as three small Node.js (Express) microservices behind an **nginx API gateway**.
nginx checks the login token (JWT) and limits every client to 100 requests per minute before a request ever reaches a service.
The whole stack starts with one command.

![The shop](docs/images/products.png)

## Highlights

- **Three independent services**: `user-service`, `product-service` and `order-service`. Each has its own database (one Postgres container, one database per service).
- **Gateway security in nginx**: the JWT is verified with `auth_request` before any `/api` call is forwarded. nginx writes the `X-User-Id` and `X-User-Role` headers itself, so a client cannot pretend to be someone else.
- **Rate limit**: 100 requests per minute per IP (plus a burst of 100). Above that, nginx answers `429` without touching the services.
- **JWT with real logout**: HS256 tokens with an expiry. Logging out puts the token id in Redis until the token would have expired, so it stops working at once.
- **Redis cache**: product reads are cached for 60 seconds and the cache is cleared on every change (admin edit, new order, cancelled order), so nobody sees old stock.
- **Safe orders**: stock is reserved with one atomic update, an order is all-or-nothing (if one item is out of stock nothing stays reserved), and cancelling returns the stock exactly once.
- **Roles**: customers and admins. Customers see only their own orders. Admins manage products and see everything.
- **Plain web front end**: login, register, products, cart, orders, admin and developer tools. No build step.
- **Tested**: 300+ automated checks (every API case for no token, bad tokens, customer and admin, plus the Redis behaviour). They run on every push in GitHub Actions.

## Architecture

```mermaid
flowchart LR
  B["Browser"] -->|":8080"| N["nginx gateway<br/>rate limit + JWT check"]
  N -. "auth_request" .-> U
  N -->|"/api/users"| U["user-service :3001"]
  N -->|"/api/products"| P["product-service :3002"]
  N -->|"/api/orders"| O["order-service :3003"]
  O -->|"reserve / release stock"| P
  U --> DB[("Postgres<br/>users_db, products_db, orders_db")]
  P --> DB
  O --> DB
  U --> R[("Redis<br/>logout list + product cache")]
  P --> R
```

Only nginx is reachable from your computer. The services, Postgres and Redis live on the internal Docker network.
More detail (request flow, order flow, Redis keys, design decisions) is in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Quick start

You need Docker with Docker Compose v2 (`docker compose version` must work).

```bash
git clone https://github.com/AhmedEbrahieemZaki/microservices.git
cd microservices
cp .env.example .env        # then open .env and change the secrets
docker compose up -d --build --wait
```

Open <http://localhost:8080>.

- **Admin:** `admin@shop.local` with the password from `.env` (default `admin123`).
- **Customer:** use the Register page.

Stop with `docker compose down`. Add `-v` to also delete the data.

## Screenshots

The screenshots use demo data that was added from the admin page.

| Log in | Cart |
|---|---|
| ![Log in](docs/images/login.png) | ![Cart](docs/images/cart.png) |

| My orders | Admin |
|---|---|
| ![My orders](docs/images/orders.png) | ![Admin](docs/images/admin.png) |

| Developer tools: JWT checks | Developer tools: rate limit |
|---|---|
| ![JWT checks](docs/images/jwt-checks.png) | ![Rate limit](docs/images/rate-limit.png) |

The developer tools page (admin only) tries changed, fake and logged-out tokens against the live gateway and fires 130 quick requests to show the `429` answers.

## API at a glance

All routes are under `http://localhost:8080`. Send and receive JSON, and send the token as `Authorization: Bearer <token>`.

| Method | Path | Who |
|---|---|---|
| POST | `/api/users/register` | anyone |
| POST | `/api/users/login` | anyone |
| POST | `/api/users/logout` | logged in |
| GET | `/api/users/me` | logged in |
| GET | `/api/users` | admin |
| GET | `/api/products`, `/api/products/:id` | anyone |
| POST, PATCH, DELETE | `/api/products`, `/api/products/:id` | admin |
| POST | `/api/orders` | logged in |
| GET | `/api/orders`, `/api/orders/:id` | logged in (your own orders; admin sees all) |
| POST | `/api/orders/:id/cancel` | logged in (your own orders; admin any) |

```bash
TOKEN=$(curl -s -X POST http://localhost:8080/api/users/login \
  -H 'content-type: application/json' \
  -d '{"email":"admin@shop.local","password":"admin123"}' | sed 's/.*"token":"\([^"]*\)".*/\1/')
curl -s http://localhost:8080/api/users/me -H "Authorization: Bearer $TOKEN"
```

Every route, request body, answer and error is documented in [docs/API.md](docs/API.md).

## Configuration

Settings live in `.env` (copy `.env.example`). Every value is optional and has the default shown.

| Variable | Default | Meaning |
|---|---|---|
| `NGINX_PORT` | `8080` | Port on your computer where the shop opens |
| `POSTGRES_USER`, `POSTGRES_PASSWORD` | `app`, `app_password` | Database login |
| `JWT_SECRET` | `change-me-jwt-secret` | Key that signs the tokens. Changing it logs everybody out |
| `JWT_EXPIRES_IN` | `1h` | How long a token works (`30m`, `7d`, or seconds as a number) |
| `INTERNAL_TOKEN` | `change-me-internal-token` | Password the services use between themselves |
| `ADMIN_EMAIL`, `ADMIN_PASSWORD` | `admin@shop.local`, `admin123` | First admin account. It is created only if it does not exist yet |

The rate limit is set in `nginx/nginx.conf` (`rate=` and `burst=`). After changing it, run `docker compose up -d --force-recreate nginx`.

## Tests

The scripts need `bash`, `curl` and `openssl`, and run against the running shop from the project folder:

```bash
bash test.sh                  # about 50 checks of the whole API through nginx
bash test.sh --rate           # also checks the rate limit (takes a minute longer)
bash api-cases.sh             # every case: no token, bad tokens, customer, admin
bash api-cases.sh --redis     # also checks the Redis cache and the logout list
```

`api-cases.sh` makes more than 200 calls, so it pauses whenever nginx answers `429`. The two scripts share the same rate limit, so wait a minute between runs.
GitHub Actions runs `test.sh` and `api-cases.sh --redis` against a freshly built stack on every push and pull request ([workflow](.github/workflows/ci.yml)).

## Project structure

```text
.
├── docker-compose.yml        the whole stack
├── .env.example              settings (copy to .env)
├── nginx/nginx.conf          gateway: rate limit, JWT check, routing
├── db/init.sql               one database per service
├── user-service/             register, login, logout, token check
├── product-service/          products, Redis cache, stock reservation
├── order-service/            orders (calls product-service for stock)
├── web/                      the pages: login, shop, cart, orders, admin, tools
├── test.sh                   quick API test through nginx
├── api-cases.sh              every API case, plus Redis checks
├── docs/                     API.md, ARCHITECTURE.md and screenshots
└── .github/workflows/ci.yml  builds the stack and runs both test scripts
```

## Good to know

This is a learning project, built to show how a gateway, JWT, Redis and a few services fit together.

- Before you run it on a real server, change `JWT_SECRET`, `INTERNAL_TOKEN`, `POSTGRES_PASSWORD` and `ADMIN_PASSWORD`, and put HTTPS in front of nginx.
- Anyone who knows `JWT_SECRET` can create a valid admin token. Keep it secret.
- Product reads (`GET /api/products`) are public. Only the web pages ask you to log in first.
- There is no payment and no shipping: an order only reserves stock.
- Product pictures are generated from the name (a colour and an icon). There are no image files.
- The login token is kept in `sessionStorage` (one browser tab) and the cart in `localStorage`.
- Clients behind the same NAT or proxy share one rate-limit counter, because nginx counts by connection address.
