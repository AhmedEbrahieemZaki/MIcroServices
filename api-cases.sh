#!/usr/bin/env bash
# api-cases.sh - runs every API case and prints: who calls, what, what status is expected, what came back.
#   who: none (no token), junk / forged / expired ... (bad tokens), user, userB, admin
#
# Usage:  bash api-cases.sh                 (uses http://localhost:8080)
#         bash api-cases.sh --redis         (also checks Redis; run it inside the project folder)
#         bash api-cases.sh http://localhost:8081
# It creates its own test users and products and removes the products at the end.
# It makes more than 200 calls, nginx allows about 100 per minute, so it pauses when nginx
# answers 429 and runs for about 2 minutes. Do not use the shop in the browser while it runs.

BASE="http://localhost:8080"
REDIS=0
for arg in "$@"; do
  case "$arg" in
    --redis) REDIS=1 ;;
    http*) BASE="$arg" ;;
  esac
done
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shop.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-admin123}"

# The JWT secret is only needed for the "forged token" cases.
SECRET="${JWT_SECRET:-}"
if [ -z "$SECRET" ] && [ -f .env ]; then SECRET=$(grep -E '^JWT_SECRET=' .env | tail -1 | cut -d= -f2-); fi
[ -z "$SECRET" ] && SECRET="change-me-jwt-secret"

BODY=$(mktemp)
HDR=$(mktemp)
WAITLOG=$(mktemp)   # one line per time we had to wait for the nginx rate limit
trap 'rm -f "$BODY" "$HDR" "$WAITLOG"' EXIT
PASS=0
FAIL=0
GOT=""

ok()   { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
title() { printf '\n== %s\n' "$1"; }

# q METHOD PATH [TOKEN] [JSON] [HEADER]   -> runs the request quietly: $GOT = status, reply in $BODY
q() {
  local args=(-s -o "$BODY" -D "$HDR" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "$4" ] && args+=(-H 'content-type: application/json' --data "$4")
  [ -n "$5" ] && args+=(-H "$5")
  # nginx allows about 100 calls per minute (plus a burst of 100). This script makes more than that,
  # so when nginx answers 429 we wait a moment and ask again. A refused call does not use up the limit.
  local tries=0
  while :; do
    GOT=$(curl "${args[@]}")
    [ "$GOT" != 429 ] && break
    [ "$tries" -ge 200 ] && break
    tries=$((tries + 1))
    [ ! -s "$WAITLOG" ] && printf '  ...    nginx rate limit reached (100 calls per minute): waiting, then asking again. This is normal and makes the script slower.\n' >&2
    echo w >> "$WAITLOG"
    sleep 0.7
  done
}
# t WHO WANT METHOD PATH [TOKEN] [JSON] [HEADER]   -> runs the request and prints one line
t() {
  local who="$1" want="$2"
  shift 2
  q "$@"
  local mark=PASS
  if [ "$GOT" = "$want" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); mark=FAIL; fi
  printf '  %s  %-11s %-6s %-30s want %s got %s  %s\n' "$mark" "[$who]" "$1" "$2" "$want" "$GOT" "$(head -c 60 "$BODY" | tr '\n' ' ')"
}
has()   { if grep -q -- "$1" "$BODY"; then ok "      reply contains: $1"; else bad "      reply should contain: $1   (reply: $(head -c 100 "$BODY"))"; fi; }
lacks() { if grep -q -- "$1" "$BODY"; then bad "      reply should NOT contain: $1"; else ok "      reply does not contain: $1"; fi; }
hdr()   { if grep -qi -- "$1" "$HDR"; then ok "      header: $1"; else bad "      header should be: $1"; fi; }
eq()    { if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1 (expected $2, got $3)"; fi; }
tfield() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" "$BODY" | head -1; }
nfield() { sed -n "s/.*\"$1\":\([0-9.]*\).*/\1/p" "$BODY" | head -1; }
stock_of() { q GET "/api/products/$1"; nfield stock; }

if ! curl -s -o /dev/null "$BASE/health"; then
  echo "Cannot reach $BASE. Is the stack running?  (docker compose ps)"
  exit 1
fi

# ---------- setup: users, products, tokens ----------
STAMP="$(date +%s)$RANDOM"
q POST /api/users/login "" "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}"
ADMIN=$(tfield token)
if [ -z "$ADMIN" ]; then echo "Cannot log in as the admin ($ADMIN_EMAIL). Check ADMIN_EMAIL and ADMIN_PASSWORD."; exit 1; fi

newuser() { # newuser NAME EMAIL -> registers and logs in; $TOK = token, $UID_ = user id
  q POST /api/users/register "" "{\"name\":\"$1\",\"email\":\"$2\",\"password\":\"secret1\"}"
  q POST /api/users/login "" "{\"email\":\"$2\",\"password\":\"secret1\"}"
  TOK=$(tfield token); UID_=$(nfield id)
}
EA="casea$STAMP@test.com"; EB="caseb$STAMP@test.com"
newuser "Case A" "$EA"; UA=$TOK; UA_ID=$UID_
newuser "Case B" "$EB"; UB=$TOK
newuser "Case C" "casec$STAMP@test.com"; UC=$TOK          # will be logged out (revoked token)
q POST /api/users/logout "$UC"

q POST /api/products "$ADMIN" "{\"name\":\"Case Item $STAMP\",\"description\":\"api cases\",\"price\":10,\"stock\":10}"; P1=$(nfield id)
q POST /api/products "$ADMIN" "{\"name\":\"Case Item B $STAMP\",\"description\":\"api cases\",\"price\":2.5,\"stock\":1}"; P2=$(nfield id)
EXTRA=""   # ids of other products created below, removed at the end

JUNK="not.a.token"
# a real token with changed contents / changed signature
H=${UA%%.*}; REST=${UA#*.}; PAY=${REST%%.*}; SIG=${REST#*.}
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
NOW=$(date +%s)
TAMP="$H.$(printf '{"role":"admin","sub":"%s","jti":"x5","exp":%s}' "$UA_ID" $((NOW + 3600)) | b64url).$SIG"
LAST=${SIG: -1}; NEWLAST=A; [ "$LAST" = A ] && NEWLAST=B
BADSIG="$H.$PAY.${SIG%?}$NEWLAST"
NONE="$(printf '{"alg":"none","typ":"JWT"}' | b64url).$(printf '{"role":"admin","sub":"1","jti":"x4","exp":%s}' $((NOW + 3600)) | b64url)."
forge() { # forge ALG SECRET PAYLOAD
  local d=sha256; [ "$1" = HS512 ] && d=sha512
  local h p s
  h=$(printf '{"alg":"%s","typ":"JWT"}' "$1" | b64url); p=$(printf '%s' "$3" | b64url)
  s=$(printf '%s' "$h.$p" | openssl dgst -$d -hmac "$2" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
WRONGKEY=$(forge HS256 "not-the-secret" "{\"role\":\"admin\",\"sub\":\"1\",\"jti\":\"x2\",\"exp\":$((NOW + 3600))}")
MINTED=$(forge HS256 "$SECRET" "{\"role\":\"admin\",\"sub\":\"1\",\"jti\":\"minted$STAMP\",\"exp\":$((NOW + 3600))}")
EXPIRED=$(forge HS256 "$SECRET" "{\"role\":\"user\",\"sub\":\"1\",\"jti\":\"x1\",\"iat\":1,\"exp\":2}")
HS512=$(forge HS512 "$SECRET" "{\"role\":\"admin\",\"sub\":\"1\",\"jti\":\"x3\",\"exp\":$((NOW + 3600))}")
q GET /api/users "$MINTED"; SECRET_OK=0; [ "$GOT" = 200 ] && SECRET_OK=1

# ---------------------------------------------------------------
title "1. nginx: health, pages, routes that must not be reachable (no token needed)"
t none 200 GET /health;                              has ok
t none 200 GET /
t none 404 GET /internal/products/1/reserve
t none 404 POST /internal/products/1/reserve "" '{"quantity":1}'
t none 404 GET /auth/verify
t none 404 GET /_auth
t none 404 GET /api/nothing;                         has "not found"
t none 401 GET /api/users/nothing                    # the token is checked before the route is looked up
t user 404 GET /api/users/nothing "$UA";             has "not found"

# ---------------------------------------------------------------
title "2. register and login (public: they work with no token, and a bad token does not matter)"
EN="new$STAMP@test.com"
t none 201 POST /api/users/register "" "{\"name\":\"New One\",\"email\":\"$EN\",\"password\":\"secret1\"}"; has '"role":"user"'
t none 409 POST /api/users/register "" "{\"name\":\"New One\",\"email\":\"$EN\",\"password\":\"secret1\"}"; has "already registered"
t junk 201 POST /api/users/register "$JUNK" "{\"name\":\"Junk Token\",\"email\":\"junk$STAMP@test.com\",\"password\":\"secret1\"}"
t none 201 POST /api/users/register "" "{\"name\":\"Wants Admin\",\"email\":\"wa$STAMP@test.com\",\"password\":\"secret1\",\"role\":\"admin\"}"; has '"role":"user"'
t none 400 POST /api/users/register "" "{\"name\":\"X\",\"email\":\"not-an-email\",\"password\":\"secret1\"}"; has "valid email"
t none 400 POST /api/users/register "" "{\"name\":\"X\",\"email\":\"s$STAMP@test.com\",\"password\":\"123\"}"; has "at least 6"
t none 400 POST /api/users/register "" "{\"email\":\"s$STAMP@test.com\",\"password\":\"secret1\"}"; has "name is required"
t none 400 POST /api/users/register
t none 400 POST /api/users/register "" '{bad json';  has "invalid JSON"
t none 200 POST /api/users/login "" "{\"email\":\"$EN\",\"password\":\"secret1\"}"; has '"token"'
t none 200 POST /api/users/login "" "{\"email\":\"$(echo "$EN" | tr a-z A-Z)\",\"password\":\"secret1\"}"   # email is not case sensitive
t junk 200 POST /api/users/login "$JUNK" "{\"email\":\"$EN\",\"password\":\"secret1\"}"
t none 401 POST /api/users/login "" "{\"email\":\"$EN\",\"password\":\"wrong\"}";  has "wrong email or password"
t none 401 POST /api/users/login "" '{"email":"nobody@test.com","password":"secret1"}'; has "wrong email or password"
t none 400 POST /api/users/login "" '{"email":"a@b.com"}';  has "required"
t none 400 POST /api/users/login

# ---------------------------------------------------------------
title "3. every kind of token against a protected route (GET /api/users/me) and a public route (GET /api/products)"
echo "     protected route: a bad token gives 401 from nginx"
t none      401 GET /api/users/me
t junk      401 GET /api/users/me "$JUNK"
t tampered  401 GET /api/users/me "$TAMP"       # payload changed, old signature
t badsig    401 GET /api/users/me "$BADSIG"     # last signature character changed
t alg-none  401 GET /api/users/me "$NONE"       # no signature at all
t wrong-key 401 GET /api/users/me "$WRONGKEY"   # signed with another secret
t revoked   401 GET /api/users/me "$UC"         # logged out: its id is in the Redis list
if [ "$SECRET_OK" = 1 ]; then
  t expired 401 GET /api/users/me "$EXPIRED"    # right signature, but exp is in the past
  t HS512   401 GET /api/users/me "$HS512"      # right secret, wrong algorithm (only HS256 is accepted)
else
  echo "     (skipped expired and HS512 cases: could not find JWT_SECRET. Run:  JWT_SECRET=yoursecret bash api-cases.sh)"
fi
t user      200 GET /api/users/me "$UA";        has "$EA"
t admin     200 GET /api/users/me "$ADMIN";     has '"role":"admin"'
echo "     public route: a bad token is simply treated as 'not logged in', so it still works"
for pair in "none:" "junk:$JUNK" "tampered:$TAMP" "badsig:$BADSIG" "alg-none:$NONE" "wrong-key:$WRONGKEY" "revoked:$UC"; do
  t "${pair%%:*}" 200 GET /api/products "${pair#*:}"
done
if [ "$SECRET_OK" = 1 ]; then
  echo "     whoever knows JWT_SECRET can make a valid token. Keep it secret; change it if it leaks (all old tokens stop working):"
  t minted 200 GET /api/users "$MINTED"
else
  echo "     (skipped the 'token made with the real secret' case: JWT_SECRET not found)"
fi

# ---------------------------------------------------------------
title "4. users: me, list, logout, header spoofing"
t none  401 GET /api/users
t junk  401 GET /api/users "$JUNK"
t user  403 GET /api/users "$UA";               has "admins only"
t admin 200 GET /api/users "$ADMIN";            has "$EA"; has "$EB"
t user  403 GET /api/users "$UA" "" "X-User-Role: admin"      # a client cannot choose its own role
t none  401 GET /api/users/me "" "" "X-User-Id: 1"            # a client cannot choose its own user id
t none  401 POST /api/users/logout
t junk  401 POST /api/users/logout "$JUNK"
newuser "Case T" "caset$STAMP@test.com"; UT=$TOK
t user  200 GET  /api/users/me "$UT"
t user  200 POST /api/users/logout "$UT";       has "logged out"
t user  401 GET  /api/users/me "$UT"                          # the same token no longer works
t user  401 POST /api/users/logout "$UT"                      # logging out twice
q POST /api/users/login "" "{\"email\":\"caset$STAMP@test.com\",\"password\":\"secret1\"}"
t user  200 GET  /api/users/me "$(tfield token)"              # a new login gives a new, working token

# ---------------------------------------------------------------
title "5. products: read (public), write (admin only)"
t none  200 GET /api/products;                  has "\"id\":$P1"
t user  200 GET /api/products "$UA"
t admin 200 GET /api/products "$ADMIN"
t none  200 GET "/api/products/$P1";            has '"price":10'
t user  200 GET "/api/products/$P1" "$UA"
t none  404 GET /api/products/999999;           has "product not found"
t none  400 GET /api/products/0;                has "invalid product id"
t none  401 GET /api/products/abc               # not a number: not a public route, so a token is needed
t user  400 GET /api/products/abc "$UA";        has "invalid product id"
t user  400 GET /api/products/-5 "$UA"
t user  400 GET /api/products/1.5 "$UA"
echo "     create"
t none  401 POST /api/products "" '{"name":"x","price":1,"stock":1}'
t junk  401 POST /api/products "$JUNK" '{"name":"x","price":1,"stock":1}'
t user  403 POST /api/products "$UA" '{"name":"x","price":1,"stock":1}';  has "admins only"
t none  401 POST /api/products "" '{"name":"x","price":1,"stock":1}' "X-User-Role: admin"
t admin 201 POST /api/products "$ADMIN" "{\"name\":\"Case Free $STAMP\",\"price\":0,\"stock\":0}"; has '"description":""'; EXTRA="$EXTRA $(nfield id)"
t admin 400 POST /api/products "$ADMIN" '{"price":1,"stock":1}';                has "name is required"
t admin 400 POST /api/products "$ADMIN" '{"name":"  ","price":1,"stock":1}';    has "name is required"
t admin 400 POST /api/products "$ADMIN" '{"name":"x","price":"5","stock":1}';   has "price must be"
t admin 400 POST /api/products "$ADMIN" '{"name":"x","price":-1,"stock":1}';    has "price must be"
t admin 400 POST /api/products "$ADMIN" '{"name":"x","price":1,"stock":1.5}';   has "stock must be"
t admin 400 POST /api/products "$ADMIN" '{"name":"x","price":1,"stock":-1}';    has "stock must be"
t admin 400 POST /api/products "$ADMIN"
t admin 400 POST /api/products "$ADMIN" '{bad json';                            has "invalid JSON"
echo "     update"
t none  401 PATCH "/api/products/$P1" "" '{"price":11}'
t user  403 PATCH "/api/products/$P1" "$UA" '{"price":11}'
t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{"price":12.5}';  has '"price":12.5'; has "Case Item"      # other fields stay
t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{"stock":10,"description":"changed"}'; has '"description":"changed"'; has '"price":12.5'
t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{}'                                      # nothing to change
t admin 404 PATCH /api/products/999999 "$ADMIN" '{"price":1}';    has "product not found"
t admin 400 PATCH /api/products/abc "$ADMIN" '{"price":1}'
t admin 400 PATCH "/api/products/$P1" "$ADMIN" '{"name":""}';     has "invalid name"
t admin 400 PATCH "/api/products/$P1" "$ADMIN" '{"price":-1}';    has "invalid price"
t admin 400 PATCH "/api/products/$P1" "$ADMIN" '{"price":"5"}';   has "invalid price"
t admin 400 PATCH "/api/products/$P1" "$ADMIN" '{"stock":1.5}';   has "invalid stock"
t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{"price":10}'
echo "     delete"
t admin 201 POST /api/products "$ADMIN" "{\"name\":\"Case Delete Me $STAMP\",\"price\":1,\"stock\":1}"; DEL=$(nfield id)
t none  401 DELETE "/api/products/$DEL"
t user  403 DELETE "/api/products/$DEL" "$UA"
t admin 204 DELETE "/api/products/$DEL" "$ADMIN"
t admin 404 DELETE "/api/products/$DEL" "$ADMIN"
t admin 400 DELETE /api/products/abc "$ADMIN"
t none  404 GET "/api/products/$DEL"

# ---------------------------------------------------------------
title "6. orders: place, list, read, cancel (needs a login; users see only their own)"
t none  401 POST /api/orders "" "{\"items\":[{\"productId\":$P1,\"quantity\":1}]}"
t junk  401 POST /api/orders "$JUNK" "{\"items\":[{\"productId\":$P1,\"quantity\":1}]}"
t none  401 POST /api/orders "" "{\"items\":[{\"productId\":$P1,\"quantity\":1}]}" "X-User-Id: 1"
t user  201 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":2}]}"; has '"status":"created"'; has '"total":20'; OA=$(nfield id)
eq "stock: 10 - 2" 8 "$(stock_of $P1)"
t admin 201 POST /api/orders "$ADMIN" "{\"items\":[{\"productId\":$P1,\"quantity\":1}]}"; OADM=$(nfield id)
eq "stock: 8 - 1" 7 "$(stock_of $P1)"
t user  201 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":1},{\"productId\":$P1,\"quantity\":1}]}"; has '"total":20'; has '"quantity":2'; OD=$(nfield id)
eq "stock: the same product twice is one line of 2" 5 "$(stock_of $P1)"
t user  409 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":99}]}"; has "not enough stock"; has "\"productId\":$P1"
t user  404 POST /api/orders "$UA" '{"items":[{"productId":999999,"quantity":1}]}';     has "product not found"
t user  409 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":2},{\"productId\":$P2,\"quantity\":2}]}"
eq "stock: first item is given back when the second one fails" 5 "$(stock_of $P1)"
eq "stock: second item untouched" 1 "$(stock_of $P2)"
echo "     bad order bodies (all 400)"
t user  400 POST /api/orders "$UA";                                              has "items must be"
t user  400 POST /api/orders "$UA" '{}'
t user  400 POST /api/orders "$UA" '{"items":[]}'
t user  400 POST /api/orders "$UA" '{"items":"1"}'
t user  400 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":0}]}"
t user  400 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":101}]}"
t user  400 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":1.5}]}"
t user  400 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":\"2\"}]}"
t user  400 POST /api/orders "$UA" '{"items":[{"productId":"1","quantity":1}]}'
t user  400 POST /api/orders "$UA" '{"items":[{"productId":0,"quantity":1}]}'
t user  400 POST /api/orders "$UA" '{"items":[{"quantity":1}]}'
LINES=""; for i in $(seq 1 21); do LINES="$LINES{\"productId\":$i,\"quantity\":1},"; done
t user  400 POST /api/orders "$UA" "{\"items\":[${LINES%,}]}"                   # more than 20 different products
t user  400 POST /api/orders "$UA" '{bad json';                                  has "invalid JSON"
eq "stock: bad orders changed nothing" 5 "$(stock_of $P1)"
echo "     list: a user sees only their own orders, the admin sees all"
t none  401 GET /api/orders
t junk  401 GET /api/orders "$JUNK"
t user  200 GET /api/orders "$UA";              has "\"id\":$OA,"; lacks "\"id\":$OADM,"
t userB 200 GET /api/orders "$UB";              has '^\[\]$'
t admin 200 GET /api/orders "$ADMIN";           has "\"id\":$OA,"; has "\"id\":$OADM,"
echo "     read one"
t none  401 GET "/api/orders/$OA"
t user  200 GET "/api/orders/$OA" "$UA";        has "\"user_id\":$UA_ID"
t userB 404 GET "/api/orders/$OA" "$UB";        has "order not found"          # not 403: other people's orders look like they do not exist
t admin 200 GET "/api/orders/$OA" "$ADMIN"
t user  404 GET /api/orders/999999 "$UA"
t user  404 GET /api/orders/abc "$UA"
echo "     cancel"
t none  401 POST "/api/orders/$OA/cancel"
t userB 404 POST "/api/orders/$OA/cancel" "$UB"
t user  200 POST "/api/orders/$OA/cancel" "$UA"; has '"status":"cancelled"'
eq "stock: given back (5 + 2)" 7 "$(stock_of $P1)"
t user  409 POST "/api/orders/$OA/cancel" "$UA"; has "already cancelled"
eq "stock: not given back twice" 7 "$(stock_of $P1)"
t admin 200 POST "/api/orders/$OD/cancel" "$ADMIN"                              # an admin may cancel anyone's order
eq "stock: given back (7 + 2)" 9 "$(stock_of $P1)"
t user  404 POST /api/orders/999999/cancel "$UA"

# ---------------------------------------------------------------
if [ "$REDIS" = 1 ]; then
  title "7. Redis: product cache, cache clearing, logout list"
  rc() { docker compose exec -T redis redis-cli "$@" 2>/dev/null | tr -d '\r'; }
  if [ "$(rc ping)" != "PONG" ]; then
    bad "Redis did not answer PING. Run this from the project folder (where docker-compose.yml is) and check:  docker compose ps redis"
  else
    eq "Redis answers PING" PONG "$(rc ping)"
    rc del products:all "product:$P1" "product:999999" > /dev/null
    echo "     product list cache (60 seconds)"
    t user 200 GET /api/products "$UA";          hdr "X-Cache: MISS"
    t user 200 GET /api/products "$UA";          hdr "X-Cache: HIT"
    t none 200 GET /api/products;                hdr "X-Cache: HIT"            # the cache is shared by everybody
    eq "key products:all is in Redis" 1 "$(rc exists products:all)"
    TTL=$(rc ttl products:all)
    if [ "$TTL" -ge 1 ] && [ "$TTL" -le 60 ]; then ok "products:all expires by itself (ttl $TTL s, 60 at most)"; else bad "unexpected ttl for products:all: $TTL"; fi
    echo "     one product cache"
    t none 200 GET "/api/products/$P1";          hdr "X-Cache: MISS"
    t none 200 GET "/api/products/$P1";          hdr "X-Cache: HIT"
    eq "key product:$P1 is in Redis" 1 "$(rc exists product:$P1)"
    echo "     a missing product is never cached"
    t none 404 GET /api/products/999999;         hdr "X-Cache: MISS"
    t none 404 GET /api/products/999999;         hdr "X-Cache: MISS"
    eq "no key for a missing product" 0 "$(rc exists product:999999)"
    echo "     changes clear the cache, so nobody sees old data"
    t none  200 GET /api/products;               hdr "X-Cache"
    t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{"price":11}'
    eq "admin change removed product:$P1" 0 "$(rc exists product:$P1)"
    eq "admin change removed products:all" 0 "$(rc exists products:all)"
    t none 200 GET "/api/products/$P1";          hdr "X-Cache: MISS"; has '"price":11'
    t none 200 GET "/api/products/$P1";          hdr "X-Cache: HIT"
    t user 201 POST /api/orders "$UA" "{\"items\":[{\"productId\":$P1,\"quantity\":1}]}"; OR=$(nfield id)
    eq "an order removed product:$P1 (the stock changed)" 0 "$(rc exists product:$P1)"
    t none 200 GET "/api/products/$P1";          hdr "X-Cache: MISS"; has '"stock":8'
    t user 200 POST "/api/orders/$OR/cancel" "$UA"
    eq "cancelling removed product:$P1 (the stock changed back)" 0 "$(rc exists product:$P1)"
    t admin 200 PATCH "/api/products/$P1" "$ADMIN" '{"price":10}'
    echo "     logout list: a logged-out token id is kept in Redis until the token would have expired"
    newuser "Case R" "caser$STAMP@test.com"; UR=$TOK
    JTI=$(echo "$UR" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | sed -n 's/.*"jti":"\([^"]*\)".*/\1/p')
    if [ -z "$JTI" ]; then bad "could not read the token id (jti) from the token"; else
      eq "before logout: nothing in the list" 0 "$(rc exists revoked:$JTI)"
      t user 200 GET /api/users/me "$UR"
      t user 200 POST /api/users/logout "$UR"
      eq "after logout: revoked:<id> is in Redis" 1 "$(rc exists revoked:$JTI)"
      TTL=$(rc ttl revoked:$JTI)
      if [ "$TTL" -ge 1 ] && [ "$TTL" -le 31536000 ]; then ok "it expires by itself when the token would have (ttl $TTL s)"; else bad "unexpected ttl for revoked:$JTI: $TTL"; fi
      t user 401 GET /api/users/me "$UR";        has "missing or invalid token"
    fi
    OTHER=$(rc --scan | grep -v -E '^(products:all|product:[0-9]+|revoked:.+)$')
    if [ -z "$OTHER" ]; then ok "Redis holds only cache keys and revoked:<id> keys (no passwords, no tokens)"; else bad "unexpected keys in Redis: $OTHER"; fi
  fi
fi

# ---------- clean up ----------
for id in $P1 $P2 $EXTRA; do q DELETE "/api/products/$id" "$ADMIN"; done

echo
WAITED=$(wc -l < "$WAITLOG" | tr -d ' ')
[ "$WAITED" -gt 0 ] && echo "(waited $WAITED times for the rate limit; that is expected, this script makes more than 100 calls)"
echo "Result: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
