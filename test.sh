#!/usr/bin/env bash
# Tests the whole API through nginx.
# Usage:  bash test.sh              (uses http://localhost:8080)
#         bash test.sh --rate       (also runs the rate limit test at the end)
#         bash test.sh http://localhost:8081

BASE="http://localhost:8080"
RATE=0
for arg in "$@"; do
  case "$arg" in
    --rate) RATE=1 ;;
    http*) BASE="$arg" ;;
  esac
done
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shop.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-admin123}"

BODY=$(mktemp)
trap 'rm -f "$BODY"' EXIT
PASS=0
FAIL=0

# call METHOD PATH [TOKEN] [JSON]  -> prints the HTTP status. The reply body goes to $BODY.
call() {
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "$4" ] && args+=(-H 'content-type: application/json' -d "$4")
  curl "${args[@]}"
}
body() { cat "$BODY"; }
text_field() { body | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }
num_field() { body | sed -n "s/.*\"$1\":\([0-9.]*\).*/\1/p"; }

check() { # check "name" expected actual
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  PASS  $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL  $1   (expected $2, got $3)"; fi
}
contains() { # contains "name" text   (the last reply must contain the text)
  if body | grep -q -- "$2"; then PASS=$((PASS + 1)); echo "  PASS  $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL  $1   (reply was: $(body | head -c 150))"; fi
}

if ! curl -s -o /dev/null "$BASE/health"; then
  echo "Cannot reach $BASE. Is the stack running?  (docker compose ps)"; exit 1
fi

echo "== nginx and public routes"
check "nginx /health"                       200 "$(call GET /health)"
check "list products without a token"       200 "$(call GET /api/products)"
contains "the 3 demo products are there"    '"Laptop"'
check "one product without a token"         200 "$(call GET /api/products/1)"
check "unknown product"                     404 "$(call GET /api/products/99999)"
check "unknown API route (JSON 404)"        404 "$(call GET /api/nothing)"
check "internal routes are not reachable"   404 "$(call POST /internal/products/1/reserve '' '{"quantity":1}')"
check "/auth/verify is not reachable"       404 "$(call GET /auth/verify)"

echo "== routes that need a token"
check "orders without token"                401 "$(call GET /api/orders)"
contains "401 answer is JSON from nginx"    'missing or invalid token'
check "create product without token"        401 "$(call POST /api/products '' '{"name":"x","price":1,"stock":1}')"
check "list users without token"            401 "$(call GET /api/users)"
check "me without token"                    401 "$(call GET /api/users/me)"

echo "== register and login"
EMAIL="user$(date +%s)$RANDOM@test.com"
check "register"                            201 "$(call POST /api/users/register '' "{\"email\":\"$EMAIL\",\"password\":\"secret1\",\"name\":\"Test User\"}")"
check "same email again"                    409 "$(call POST /api/users/register '' "{\"email\":\"$EMAIL\",\"password\":\"secret1\",\"name\":\"Test User\"}")"
check "invalid email"                       400 "$(call POST /api/users/register '' '{"email":"nope","password":"secret1","name":"x"}')"
check "short password"                      400 "$(call POST /api/users/register '' '{"email":"a@b.com","password":"123","name":"x"}')"
check "wrong password"                      401 "$(call POST /api/users/login '' "{\"email\":\"$EMAIL\",\"password\":\"wrong\"}")"
check "login"                               200 "$(call POST /api/users/login '' "{\"email\":\"$EMAIL\",\"password\":\"secret1\"}")"
TOKEN=$(text_field token)
DOTS=$(printf '%s' "$TOKEN" | tr -cd '.' | wc -c)
check "token has 3 parts (header.payload.signature)" 2 "$DOTS"

echo "== the JWT is checked"
check "valid token: my profile"             200 "$(call GET /api/users/me "$TOKEN")"
contains "profile shows my email"           "$EMAIL"
check "valid token: my orders"              200 "$(call GET /api/orders "$TOKEN")"
H=${TOKEN%%.*}; REST=${TOKEN#*.}; P=${REST%%.*}; SIG=${REST#*.}
FIRST=${SIG:0:1}; NEW=A; [ "$FIRST" = A ] && NEW=B
check "signature changed"                   401 "$(call GET /api/orders "$H.$P.$NEW${SIG:1}")"
ADMIN_PAYLOAD=$(printf '{"role":"admin","sub":"1","jti":"x","exp":9999999999}' | base64 | tr -d '=\n' | tr '+/' '-_')
check "payload changed to admin, old signature" 401 "$(call GET /api/users "$H.$ADMIN_PAYLOAD.$SIG")"
check "random text as token"                401 "$(call GET /api/orders 'not.a.token')"
NONE_HEADER=$(printf '{"alg":"none","typ":"JWT"}' | base64 | tr -d '=\n' | tr '+/' '-_')
check "unsigned token (alg none)"           401 "$(call GET /api/orders "$NONE_HEADER.$P.")"

echo "== roles"
check "normal user cannot list users"       403 "$(call GET /api/users "$TOKEN")"
check "normal user cannot create product"   403 "$(call POST /api/products "$TOKEN" '{"name":"x","price":1,"stock":1}')"
check "admin login"                         200 "$(call POST /api/users/login '' "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}")"
ADMIN_TOKEN=$(text_field token)
check "admin lists users"                   200 "$(call GET /api/users "$ADMIN_TOKEN")"
check "admin creates a product"             201 "$(call POST /api/products "$ADMIN_TOKEN" '{"name":"Test Mouse","description":"USB","price":9.5,"stock":5}')"
NEW_ID=$(num_field id)
check "admin changes the price"             200 "$(call PATCH /api/products/$NEW_ID "$ADMIN_TOKEN" '{"price":12.25}')"
check "invalid product is refused"          400 "$(call POST /api/products "$ADMIN_TOKEN" '{"name":"x","price":-5,"stock":1}')"

echo "== orders and stock"
call GET /api/products/$NEW_ID > /dev/null; STOCK0=$(num_field stock)
check "place an order for 2 mice"           201 "$(call POST /api/orders "$TOKEN" "{\"items\":[{\"productId\":$NEW_ID,\"quantity\":2}]}")"
ORDER_ID=$(num_field id)
contains "order total is 24.5"              '"total":24.5'
call GET /api/products/$NEW_ID > /dev/null
check "stock went down by 2"                $((STOCK0 - 2)) "$(num_field stock)"
check "ordering more than the stock"        409 "$(call POST /api/orders "$TOKEN" "{\"items\":[{\"productId\":$NEW_ID,\"quantity\":50}]}")"
check "unknown product in an order"         404 "$(call POST /api/orders "$TOKEN" '{"items":[{"productId":99999,"quantity":1}]}')"
check "empty order"                         400 "$(call POST /api/orders "$TOKEN" '{"items":[]}')"
check "order without token"                 401 "$(call POST /api/orders '' "{\"items\":[{\"productId\":$NEW_ID,\"quantity\":1}]}")"
check "I can open my order"                 200 "$(call GET /api/orders/$ORDER_ID "$TOKEN")"
check "admin sees all orders"               200 "$(call GET /api/orders "$ADMIN_TOKEN")"

EMAIL2="other$(date +%s)$RANDOM@test.com"
call POST /api/users/register '' "{\"email\":\"$EMAIL2\",\"password\":\"secret2\",\"name\":\"Other\"}" > /dev/null
call POST /api/users/login '' "{\"email\":\"$EMAIL2\",\"password\":\"secret2\"}" > /dev/null
TOKEN2=$(text_field token)
check "another user cannot open my order"   404 "$(call GET /api/orders/$ORDER_ID "$TOKEN2")"
check "another user cannot cancel it"       404 "$(call POST /api/orders/$ORDER_ID/cancel "$TOKEN2")"

check "cancel my order"                     200 "$(call POST /api/orders/$ORDER_ID/cancel "$TOKEN")"
contains "status is cancelled"              '"status":"cancelled"'
call GET /api/products/$NEW_ID > /dev/null
check "stock came back"                     "$STOCK0" "$(num_field stock)"
check "cancel again is refused"             409 "$(call POST /api/orders/$ORDER_ID/cancel "$TOKEN")"

echo "== cleanup and logout"
check "admin deletes the test product"      204 "$(call DELETE /api/products/$NEW_ID "$ADMIN_TOKEN")"
check "deleted product is gone"             404 "$(call GET /api/products/$NEW_ID)"
check "logout"                              200 "$(call POST /api/users/logout "$TOKEN")"
check "the same token is refused after logout" 401 "$(call GET /api/orders "$TOKEN")"

if [ "$RATE" = 1 ]; then
  echo "== rate limit (150 quick requests to /api/products)"
  echo "         waiting 60 seconds so the limit starts empty (the tests above used some of it)"
  sleep 60
  OK=0; LIMITED=0
  for i in $(seq 1 150); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/products")
    [ "$code" = 200 ] && OK=$((OK + 1))
    [ "$code" = 429 ] && LIMITED=$((LIMITED + 1))
  done
  echo "         answered 200: $OK    answered 429: $LIMITED"
  if [ "$LIMITED" -gt 0 ] && [ "$OK" -ge 95 ] && [ "$OK" -le 120 ]; then PASS=$((PASS + 1)); echo "  PASS  rate limit works (about 100 allowed, then 429)"
  else FAIL=$((FAIL + 1)); echo "  FAIL  rate limit did not behave as expected"; fi
fi

echo
echo "Result: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
