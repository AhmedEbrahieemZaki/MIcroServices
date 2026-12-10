# API reference

All routes go through the nginx gateway. With the default settings the base URL is `http://localhost:8080`.

- Requests and answers are JSON (`content-type: application/json`).
- Errors always look like `{ "error": "message" }`.
- Protected routes need `Authorization: Bearer <token>`. You get a token from `POST /api/users/login`.
- Ids are whole numbers. Money values are numbers (for example `899.99`).

- [Who can call what](#who-can-call-what)
- [Users](#users)
- [Products](#products)
- [Orders](#orders)
- [Gateway behaviour](#gateway-behaviour)
- [Status codes](#status-codes)

## Who can call what

"Bad token" means any token that does not pass the check: random text, a changed payload, a changed signature, no signature (`alg: none`), a token signed with another key, an expired token, a token with another algorithm (only HS256 is accepted), or a token that was logged out.

| Call | No token | Bad token | Customer | Admin |
|---|---|---|---|---|
| `POST /api/users/register` | 201 | same as no token | 201 | 201 |
| `POST /api/users/login` | 200 | same as no token | 200 | 200 |
| `POST /api/users/logout` | 401 | 401 | 200 | 200 |
| `GET /api/users/me` | 401 | 401 | 200 | 200 |
| `GET /api/users` | 401 | 401 | **403** | 200 |
| `GET /api/products` | 200 | 200 | 200 | 200 |
| `GET /api/products/{id}` | 200 | 200 | 200 | 200 |
| `POST /api/products` | 401 | 401 | **403** | 201 |
| `PATCH /api/products/{id}` | 401 | 401 | **403** | 200 |
| `DELETE /api/products/{id}` | 401 | 401 | **403** | 204 |
| `POST /api/orders` | 401 | 401 | 201 | 201 |
| `GET /api/orders` | 401 | 401 | 200, own orders | 200, all orders |
| `GET /api/orders/{id}` | 401 | 401 | 200 own, **404** other people's | 200 any |
| `POST /api/orders/{id}/cancel` | 401 | 401 | 200 own, **404** other people's | 200 any |

Notes:

- Register, login and product reads are public. A bad token sent to one of them is treated as "not logged in", so the call still works.
- A customer who reads or cancels someone else's order gets `404`, not `403`, so order ids do not leak.
- Without a token, `GET /api/products/abc` (an id that is not a number) answers `401`, because only numeric ids are public. With a token it answers `400`.

## Users

### `POST /api/users/register`

Creates a customer account. A `role` in the body is ignored, so nobody can register as an admin.

```json
{ "name": "Doc User", "email": "doc@example.com", "password": "secret1" }
```

`201`
```json
{ "id": 3, "email": "doc@example.com", "name": "Doc User", "role": "user" }
```

| Status | Message |
|---|---|
| 400 | `a valid email is required`, `password must be at least 6 characters`, `name is required`, `invalid JSON` |
| 409 | `email is already registered` |

### `POST /api/users/login`

```json
{ "email": "doc@example.com", "password": "secret1" }
```

`200`
```json
{
  "token": "<jwt>",
  "user": { "id": 3, "email": "doc@example.com", "name": "Doc User", "role": "user" }
}
```

The email is not case sensitive. The token is an HS256 JWT with the claims `sub` (user id), `role`, `jti` (a unique token id), `iat` and `exp`. It works for `JWT_EXPIRES_IN` (default one hour).

| Status | Message |
|---|---|
| 400 | `email and password are required` |
| 401 | `wrong email or password` (also for an unknown email, so it reveals nothing) |

### `POST /api/users/logout`

Needs a token. The token stops working immediately.

`200`
```json
{ "message": "logged out" }
```

Logging out twice gives `401`, because the first logout already cancelled that token. Log in again to get a new one.

### `GET /api/users/me`

Needs a token.

`200`
```json
{ "id": 3, "email": "doc@example.com", "name": "Doc User", "role": "user", "created_at": "2026-01-15T10:30:00.000000+00:00" }
```

### `GET /api/users`

Admin only. Lists all users (same fields as `/me`).

| Status | Message |
|---|---|
| 403 | `admins only` |

## Products

### `GET /api/products`

Public. The answer is cached in Redis for 60 seconds. The `X-Cache` header says `HIT` or `MISS`.

`200`
```json
[
  { "id": 1, "name": "Laptop", "description": "14 inch laptop", "price": 899.99, "stock": 10 },
  { "id": 2, "name": "Phone", "description": "Smartphone 128 GB", "price": 499.5, "stock": 25 }
]
```

A fresh database contains three products: Laptop, Phone and Headphones.

### `GET /api/products/{id}`

Public. One product (same fields).

| Status | Message |
|---|---|
| 400 | `invalid product id` (for `0`, `abc`, `-5`, `1.5`) |
| 404 | `product not found` (a missing product is never cached) |

### `POST /api/products`

Admin only.

```json
{ "name": "Docs Widget", "description": "for the docs", "price": 12.5, "stock": 5 }
```

`201`
```json
{ "id": 8, "name": "Docs Widget", "description": "for the docs", "price": 12.5, "stock": 5 }
```

`description` is optional (default empty). A price of `0` and a stock of `0` are allowed.

| Status | Message |
|---|---|
| 400 | `name is required`, `price must be a number >= 0`, `stock must be a whole number >= 0`, `invalid JSON` |
| 403 | `admins only` |

### `PATCH /api/products/{id}`

Admin only. Only the fields you send change. `{}` is a harmless `200`.

```json
{ "price": 10 }
```

`200` returns the whole product.

| Status | Message |
|---|---|
| 400 | `invalid name`, `invalid price`, `invalid stock`, `invalid product id` |
| 404 | `product not found` |

### `DELETE /api/products/{id}`

Admin only. `204` with no body. A second delete gives `404 product not found`.

## Orders

Every order route needs a token.

### `POST /api/orders`

```json
{ "items": [ { "productId": 8, "quantity": 2 } ] }
```

`201`
```json
{
  "id": 4,
  "user_id": 3,
  "status": "created",
  "total": 20,
  "items": [ { "name": "Docs Widget", "price": 10, "quantity": 2, "productId": 8 } ],
  "created_at": "2026-01-15T10:30:00.000000+00:00"
}
```

Rules:

- 1 to 20 different products, each with a whole `quantity` from 1 to 100. The same product listed twice becomes one line.
- The prices are copied from the products at the time of the order.
- Stock is reserved with one atomic update per product. An order is all or nothing: if the second item fails, the stock of the first item is given back.

| Status | Answer |
|---|---|
| 400 | `items must be a list of { productId, quantity } (1-20 items, quantity 1-100)` or `invalid JSON` |
| 404 | `{ "error": "product not found", "productId": 999999 }` |
| 409 | `{ "error": "not enough stock", "productId": 8 }` |
| 502, 503 | `could not reserve stock`, or `product-service is not available`. Any stock already taken is given back |

### `GET /api/orders`

A customer sees their own orders. An admin sees all orders. Newest first, at most 100.

### `GET /api/orders/{id}`

One order. Someone else's order, a missing order and an id that is not a number all answer `404 { "error": "order not found" }`.

### `POST /api/orders/{id}/cancel`

Cancels an order and returns the stock. `200` returns the order with `"status": "cancelled"`.

| Status | Message |
|---|---|
| 404 | `order not found` |
| 409 | `order is already cancelled` (the stock is returned only once) |

## Gateway behaviour

These answers come from nginx itself.

| Situation | Answer |
|---|---|
| More than about 100 requests per minute from one IP | `429 { "error": "too many requests, try again in a minute" }`, checked **before** the token |
| Unknown route under `/api/` | `404 { "error": "not found" }` (without a token, `/api/users/nothing` answers `401` first) |
| `/internal/...`, `/auth/verify`, `/_auth` | `404` from nginx. These are for the services only |
| `GET /health` | `200 ok` |
| Client sends its own `X-User-Id` or `X-User-Role` | Replaced by nginx. They cannot be used to become someone else |

**Rate limit in detail.** The limit is one request every 0.6 seconds (100 per minute) with a burst of 100 on top, counted per client IP. The three prefixes `/api/users`, `/api/products` and `/api/orders` share one counter. In practice about 101 quick requests pass, then one more every 0.6 seconds. After a minute without requests you get the full burst again. Web pages and `/health` are not limited.

**Caching.** `GET /api/products` and `GET /api/products/{id}` are cached in Redis for 60 seconds. The cache is cleared when an admin creates, changes or deletes a product, and when an order is placed or cancelled.

## Status codes

| Code | Meaning |
|---|---|
| 200, 201, 204 | Success (OK, created, no content) |
| 400 | The request is wrong (validation message in `error`) |
| 401 | Missing or invalid token (`missing or invalid token`), or wrong login |
| 403 | Logged in, but not allowed (`admins only`) |
| 404 | Not found (also used for other people's orders) |
| 409 | Conflict (email already registered, not enough stock, already cancelled) |
| 429 | Too many requests |
