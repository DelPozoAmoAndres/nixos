#!/usr/bin/env bash
# GEC-1310 · F2 — batería offline de gh-app-token.sh
#
# No toca GitHub ni necesita credenciales reales: genera una clave RSA local,
# levanta un mock HTTP y comprueba el contrato del helper (JWT verificable,
# acuñado, caché, y sobre todo que un fallo NUNCA pise credenciales buenas).
#
# Uso: bash scripts/gh-app-token.test.sh [-v]

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/gh-app-token.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1" "condición: $2"; fi; }
vlog() { [ "$VERBOSE" = 1 ] && printf '       %s\n' "$*"; return 0; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gh-app-token-test.XXXXXX")"
MOCK_PID=""
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

OPENSSL=""
for p in "$(command -v openssl 2>/dev/null)" /nix/store/*openssl-*/bin/openssl; do
  [ -x "$p" ] && { OPENSSL="$p"; break; }
done
[ -n "$OPENSSL" ] || { echo "no hay openssl: no puedo ejecutar la batería" >&2; exit 77; }
export GH_APP_OPENSSL_BIN="$OPENSSL"

# ── clave y entorno aislado ─────────────────────────────────────────────────
export HOME="$WORK/home"; mkdir -p "$HOME/.config/gh" "$HOME/.config/git"
KEY="$WORK/app.pem"; PUB="$WORK/app.pub"
"$OPENSSL" genrsa -out "$KEY" 2048 >/dev/null 2>&1 || { echo "genrsa falló" >&2; exit 1; }
"$OPENSSL" rsa -in "$KEY" -pubout -out "$PUB" >/dev/null 2>&1

export GH_APP_ID="424242"
export GH_APP_PRIVATE_KEY_FILE="$KEY"
export GH_APP_OWNER="DelPozoAmoAndres"
export GH_APP_HOSTS_FILE="$HOME/.config/gh/hosts.yml"
export GH_APP_CRED_FILE="$HOME/.config/git/credentials"
export GH_APP_CACHE_FILE="$HOME/.cache/gh-app-token"
export GH_APP_LOCK_FILE="$WORK/lock"

# ── mock ────────────────────────────────────────────────────────────────────
SCENARIO="$WORK/scenario.json"
REQLOG="$WORK/requests.log"
PORTFILE="$WORK/port"
: > "$REQLOG"

cat > "$WORK/mock.py" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

scen_path, log_path, port_path = sys.argv[1], sys.argv[2], sys.argv[3]

def scen():
    with open(scen_path) as f:
        return json.load(f)

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _record(self):
        with open(log_path, "a") as f:
            f.write("%s %s auth=%s\n" % (self.command, self.path,
                    self.headers.get("Authorization", "")))

    def do_GET(self):
        self._record()
        s = scen()
        if s.get("reject_jwt"):
            return self._send(401, {"message": "A JSON web token could not be decoded"})
        if self.path == "/app/installations":
            return self._send(200, s.get("installations", []))
        return self._send(404, {"message": "Not Found"})

    def do_POST(self):
        self._record()
        s = scen()
        if s.get("reject_jwt"):
            return self._send(401, {"message": "A JSON web token could not be decoded"})
        if self.path.startswith("/app/installations/") and self.path.endswith("/access_tokens"):
            return self._send(201, s.get("token_response", {}))
        return self._send(404, {"message": "Not Found"})

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(port_path, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY

python3 "$WORK/mock.py" "$SCENARIO" "$REQLOG" "$PORTFILE" &
MOCK_PID=$!
for _ in $(seq 1 100); do [ -s "$PORTFILE" ] && break; sleep 0.05; done
[ -s "$PORTFILE" ] || { echo "el mock no arrancó" >&2; exit 1; }
export GH_APP_API_URL="http://127.0.0.1:$(cat "$PORTFILE")"
vlog "mock en $GH_APP_API_URL"

# ── utilidades de escenario ─────────────────────────────────────────────────
future_iso() { date -u -d "@$(( $(date -u +%s) + ${1:-3600} ))" +%Y-%m-%dT%H:%M:%SZ; }
past_iso()   { date -u -d "@$(( $(date -u +%s) - ${1:-60} ))"   +%Y-%m-%dT%H:%M:%SZ; }
reset_log()  { : > "$REQLOG"; }
req_count()  { wc -l < "$REQLOG" | tr -d ' '; }

scenario_tuple() { # scenario_tuple <installations-json> <token> <expires_at>
  cat > "$SCENARIO" <<JSON
{"installations":[{"id":777,"account":{"login":"DelPozoAmoAndres"}}],
 "token_response":{"token":"$2","expires_at":"$3"}}
JSON
  [ -n "${1:-}" ] && cat > "$SCENARIO" <<JSON
{"installations":$1,"token_response":{"token":"$2","expires_at":"$3"}}
JSON
  return 0
}

TOKEN_GOOD="ghs_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TOKEN_ALT="ghs_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

echo "gh-app-token.sh — batería offline"
echo
echo "1) camino feliz — token en stdout"
scenario_tuple "" "$TOKEN_GOOD" "$(future_iso 3600)"
reset_log
out="$("$SCRIPT" 2>"$WORK/err1")"; rc=$?
check "exit 0"                  "[ $rc -eq 0 ]"
check "stdout = token del mock" "[ \"$out\" = \"$TOKEN_GOOD\" ]"
check "stderr no filtra token"  "! grep -qF ghs_ '$WORK/err1'"
check "2 llamadas (installations + token)" "[ $(req_count) -eq 2 ]"

echo
echo "2) JWT: firma verificable y claims correctos"
jwt="$(sed -n '1s/.*auth=Bearer //p' "$REQLOG")"
[ -n "$jwt" ] || jwt="$(tail -1 "$REQLOG" | sed 's/.*auth=Bearer //')"
check "el header lleva un JWT" "printf '%s' '$jwt' | grep -qE '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$'"
printf '%s' "$jwt" | cut -d. -f1 | tr '_-' '/+' | { read -r h; python3 -c "
import base64,sys
s=sys.argv[1]; s+='='*((4-len(s)%4)%4)
print(base64.b64decode(s).decode())" "$h"; } > "$WORK/h.json"
printf '%s' "$jwt" | cut -d. -f2 | tr '_-' '/+' | { read -r p; python3 -c "
import base64,sys
s=sys.argv[1]; s+='='*((4-len(s)%4)%4)
print(base64.b64decode(s).decode())" "$p"; } > "$WORK/p.json"
printf '%s' "$jwt" | cut -d. -f3 | tr '_-' '/+' > "$WORK/sig.b64"
printf '%s' "$(cut -d. -f1,2 <<<"$jwt")" > "$WORK/signed.txt"
base64 -d "$WORK/sig.b64" > "$WORK/sig.bin" 2>/dev/null
check "alg=RS256"                "[ \"$(jq -r .alg "$WORK/h.json")\" = RS256 ]"
check "iss = GH_APP_ID"          "[ \"$(jq -r .iss "$WORK/p.json")\" = 424242 ]"
check "exp - iat = 600s"         "[ $(( $(jq -r .exp "$WORK/p.json") - $(jq -r .iat "$WORK/p.json") )) -eq 600 ]"
check "firma válida con la pública" \
  "'$OPENSSL' dgst -sha256 -verify '$PUB' -signature '$WORK/sig.bin' '$WORK/signed.txt' >/dev/null 2>&1"

echo
echo "3) --write materializa hosts.yml y credentials (0600, sin temporales)"
scenario_tuple "" "$TOKEN_GOOD" "$(future_iso 3600)"
reset_log
"$SCRIPT" --write 2>"$WORK/err3"; rc=$?
check "exit 0"                        "[ $rc -eq 0 ]"
check "hosts.yml lleva el token"      "grep -qF '$TOKEN_GOOD' '$GH_APP_HOSTS_FILE'"
check "hosts.yml 0600"                "[ \"$(stat -c %a "$GH_APP_HOSTS_FILE")\" = 600 ]"
check "credentials lleva el token"    "grep -qF 'x-access-token:$TOKEN_GOOD@github.com' '$GH_APP_CRED_FILE'"
check "credentials 0600"              "[ \"$(stat -c %a "$GH_APP_CRED_FILE")\" = 600 ]"
check "conserva la línea de gitea"    "grep -qF 'git.asealab.lan' '$GH_APP_CRED_FILE'"
check "sin temporales en el destino"  "! ls -a \"$(dirname "$GH_APP_HOSTS_FILE")\" | grep -q '^\.hosts.yml\.'"

echo
echo "4) caché — la segunda llamada no vuelve a la API"
scenario_tuple "" "$TOKEN_ALT" "$(future_iso 3600)"
reset_log
out="$("$SCRIPT" 2>/dev/null)"
check "reutiliza el token cacheado" "[ \"$out\" = \"$TOKEN_GOOD\" ]"
check "0 llamadas nuevas"           "[ $(req_count) -eq 0 ]"

echo
echo "5) token caducado — exit 6 y NO pisa las credenciales buenas"
before_hosts="$(cat "$GH_APP_HOSTS_FILE")"
rm -f "$GH_APP_CACHE_FILE"
scenario_tuple "" "ghs_cccccccccccccccccccccccccccccccccccc" "$(past_iso 30)"
reset_log
"$SCRIPT" --write 2>"$WORK/err5"; rc=$?
check "exit 6"                           "[ $rc -eq 6 ]"
check "hosts.yml intacto"                "[ \"$(cat "$GH_APP_HOSTS_FILE")\" = \"$before_hosts\" ]"
check "no se cacheó nada"                "[ ! -s \"$GH_APP_CACHE_FILE\" ]"

echo
echo "6) token con TTL insuficiente (300s < 600s) — exit 6"
rm -f "$GH_APP_CACHE_FILE"
scenario_tuple "" "ghs_dddddddddddddddddddddddddddddddddddd" "$(future_iso 300)"
"$SCRIPT" >/dev/null 2>&1; rc=$?
check "exit 6"                           "[ $rc -eq 6 ]"

echo
echo "7) instalación ambigua sin coincidencia de owner — exit 4, sin POST"
rm -f "$GH_APP_CACHE_FILE"
cat > "$SCENARIO" <<JSON
{"installations":[{"id":1,"account":{"login":"alguien"}},{"id":2,"account":{"login":"otro"}}],
 "token_response":{"token":"$TOKEN_GOOD","expires_at":"$(future_iso 3600)"}}
JSON
reset_log
"$SCRIPT" >/dev/null 2>"$WORK/err7"; rc=$?
check "exit 4"                           "[ $rc -eq 4 ]"
check "sólo GET /app/installations"      "[ $(req_count) -eq 1 ] && ! grep -q 'access_tokens' '$REQLOG'"
check "el error nombra las instalaciones" "grep -q 'alguien,otro' '$WORK/err7'"

echo
echo "8) instalación elegida por owner entre varias — POST al id correcto"
rm -f "$GH_APP_CACHE_FILE"
cat > "$SCENARIO" <<JSON
{"installations":[{"id":11,"account":{"login":"alguien"}},{"id":777,"account":{"login":"DelPozoAmoAndres"}}],
 "token_response":{"token":"$TOKEN_GOOD","expires_at":"$(future_iso 3600)"}}
JSON
reset_log
"$SCRIPT" >/dev/null 2>&1; rc=$?
check "exit 0"                           "[ $rc -eq 0 ]"
check "POST a la instalación 777"        "grep -q 'POST /app/installations/777/access_tokens' '$REQLOG'"

echo
echo "9) JWT rechazado por la API — exit 5"
rm -f "$GH_APP_CACHE_FILE"
printf '{"reject_jwt":true,"installations":[],"token_response":{}}' > "$SCENARIO"
"$SCRIPT" >/dev/null 2>&1; rc=$?
check "exit 5"                           "[ $rc -eq 5 ]"

echo
echo "10) clave ilegible o no-RSA — exit 3, sin tocar ficheros"
rm -f "$GH_APP_CACHE_FILE"
scenario_tuple "" "$TOKEN_GOOD" "$(future_iso 3600)"
echo "no soy una clave" > "$WORK/badkey.pem"
GH_APP_PRIVATE_KEY_FILE="$WORK/badkey.pem" "$SCRIPT" >/dev/null 2>&1; rc=$?
check "exit 3"                           "[ $rc -eq 3 ]"
GH_APP_PRIVATE_KEY_FILE="$WORK/nope.pem" "$SCRIPT" >/dev/null 2>&1; rc=$?
check "clave ausente — exit 2"           "[ $rc -eq 2 ]"

echo
echo "11) --git-credential (get imprime, store/erase no)"
rm -f "$GH_APP_CACHE_FILE"
scenario_tuple "" "$TOKEN_GOOD" "$(future_iso 3600)"
printf 'protocol=https\nhost=github.com\n\n' | "$SCRIPT" --git-credential get > "$WORK/git.out" 2>/dev/null; rc=$?
check "exit 0"                            "[ $rc -eq 0 ]"
check "username"                          "grep -qx 'username=x-access-token' '$WORK/git.out'"
check "password = token"                  "grep -qx 'password=$TOKEN_GOOD' '$WORK/git.out'"
printf 'protocol=https\nhost=github.com\n\n' | "$SCRIPT" --git-credential store > "$WORK/git.store" 2>/dev/null; rc=$?
check "store: sin salida y exit 0"        "[ $rc -eq 0 ] && [ ! -s '$WORK/git.store' ]"
printf 'protocol=https\nhost=github.com\n\n' | "$SCRIPT" --git-credential erase > "$WORK/git.erase" 2>/dev/null; rc=$?
check "erase: sin salida y exit 0"        "[ $rc -eq 0 ] && [ ! -s '$WORK/git.erase' ]"

echo
echo "12) uso incorrecto — exit 8"
"$SCRIPT" --nope >/dev/null 2>&1; rc=$?
check "exit 8"                            "[ $rc -eq 8 ]"
APP_ID_SAVED="$GH_APP_ID"; GH_APP_ID="abc" "$SCRIPT" >/dev/null 2>&1; rc=$?
check "GH_APP_ID no numérico — exit 2"    "[ $rc -eq 2 ]"
GH_APP_ID="$APP_ID_SAVED"

echo
echo "───────────────────────────────────────────"
printf 'resultado: %d ok, %d fallos\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
