#!/usr/bin/env bash
# GEC-1310 · F2 — token de instalación de una GitHub App, sin persistirlo nunca
# en el repositorio ni en un hilo.
#
# POR QUÉ EXISTE
#   F2 exige que 0 repos ajenos sean alcanzables con el credencial de los
#   agentes. Un PAT clásico no permite seleccionar repos (su alcance es la
#   CUENTA), así que la vía aprobada es una GitHub App instalada *Only on this
#   account*: el token de instalación sólo ve los repos de esa cuenta.
#
#   El precio: los tokens de instalación CADUCAN A LA HORA y no existe un
#   valor estático que sops-nix pueda inyectar (a diferencia del PAT actual,
#   `secrets.yaml:github_token` -> `~/.config/git/credentials` y
#   `~/.config/gh/hosts.yml`). Este script los acuña a demanda y, si se le
#   pide, los materializa en los dos ficheros que leen git y gh.
#
# MODOS
#   gh-app-token.sh                     imprime el token en stdout
#   gh-app-token.sh --git-credential    protocolo credential.helper de git
#                                       (lee `get` por stdin, imprime usuario y
#                                       contraseña); `store`/`erase` son no-op
#   gh-app-token.sh --write             reescribe GH_APP_HOSTS_FILE (hosts.yml
#                                       de gh) y GH_APP_CRED_FILE (git creds)
#
# VARIABLES
#   GH_APP_ID                     (obligatoria) id numérico de la App
#   GH_APP_PRIVATE_KEY_FILE       (obligatoria) ruta del .pem descargado
#   GH_APP_INSTALLATION_ID        opcional; si falta se resuelve por la API
#   GH_APP_OWNER                  cuenta cuya instalación se elige (por defecto
#                                 DelPozoAmoAndres)
#   GH_APP_API_URL                override de la API (sólo para tests)
#   GH_APP_HOSTS_FILE             destino de --write (por defecto
#                                 ~/.config/gh/hosts.yml)
#   GH_APP_CRED_FILE              destino de --write (por defecto
#                                 ~/.config/git/credentials)
#   GH_APP_CACHE_FILE             caché del token (por defecto
#                                 ~/.cache/gh-app-token)
#   GH_APP_OPENSSL_BIN            binario openssl (por defecto el del PATH)
#
# SALIDAS
#   0  ok
#   2  configuración incompleta o ilegible
#   3  fallo al construir/firmar el JWT
#   4  instalación no encontrada o ambigua
#   5  la API rechazó el acuñado del token
#   6  token inválido o con menos de GH_APP_MIN_TTL segundos de vida
#   7  fallo al materializar los ficheros
#   8  uso incorrecto
#
# El token NUNCA se escribe en el log ni en stderr: sólo en stdout o en los
# ficheros 0600 de destino.

set -uo pipefail

readonly API_DEFAULT="https://api.github.com"
readonly OWNER_DEFAULT="DelPozoAmoAndres"
readonly MIN_TTL_DEFAULT=600
readonly JWT_LIFETIME=540   # 9 min (GitHub acepta hasta 10)

API="${GH_APP_API_URL:-$API_DEFAULT}"
APP_ID="${GH_APP_ID:-}"
KEY_FILE="${GH_APP_PRIVATE_KEY_FILE:-}"
INSTALLATION_ID="${GH_APP_INSTALLATION_ID:-}"
OWNER="${GH_APP_OWNER:-$OWNER_DEFAULT}"
HOSTS_FILE="${GH_APP_HOSTS_FILE:-$HOME/.config/gh/hosts.yml}"
CRED_FILE="${GH_APP_CRED_FILE:-$HOME/.config/git/credentials}"
CACHE_FILE="${GH_APP_CACHE_FILE:-$HOME/.cache/gh-app-token}"
MIN_TTL="${GH_APP_MIN_TTL:-$MIN_TTL_DEFAULT}"

MODE="print"
case "${1:-}" in
  "")                MODE="print" ;;
  --git-credential)  MODE="git" ;;
  --write)           MODE="write" ;;
  -h|--help)         sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *)                 echo "uso: ${0##*/} [--write|--git-credential]" >&2; exit 8 ;;
esac

log() { printf 'gh-app-token: %s\n' "$*" >&2; }

die() { log "$2"; exit "$1"; }

# ── dependencias ────────────────────────────────────────────────────────────
resolve_openssl() {
  if [ -n "${GH_APP_OPENSSL_BIN:-}" ]; then printf '%s' "$GH_APP_OPENSSL_BIN"; return 0; fi
  if command -v openssl >/dev/null 2>&1; then command -v openssl; return 0; fi
  # Fallback fuera de nix-shell: el primero del store que exista.
  local p
  for p in /nix/store/*openssl-*/bin/openssl; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  return 1
}

OPENSSL="$(resolve_openssl)" || die 2 "no encuentro 'openssl' (define GH_APP_OPENSSL_BIN)"
command -v jq   >/dev/null 2>&1 || die 2 "falta 'jq'"
command -v curl >/dev/null 2>&1 || die 2 "falta 'curl'"

[ -n "$APP_ID" ] || die 2 "falta GH_APP_ID"
case "$APP_ID" in (''|*[!0-9]*) die 2 "GH_APP_ID debe ser numérico" ;; esac
[ -n "$KEY_FILE" ] || die 2 "falta GH_APP_PRIVATE_KEY_FILE"
[ -r "$KEY_FILE" ] || die 2 "no puedo leer GH_APP_PRIVATE_KEY_FILE=$KEY_FILE"

# ── JWT (RS256) ─────────────────────────────────────────────────────────────
b64url() { "$OPENSSL" base64 -A | tr '+/' '-_' | tr -d '='; }

build_jwt() {
  local now header payload input sig
  now="$(date -u +%s)" || die 3 "no puedo leer el reloj"
  header='{"alg":"RS256","typ":"JWT"}'
  payload="$(jq -cn --arg iss "$APP_ID" --argjson iat "$((now - 60))" \
                  --argjson exp "$((now + JWT_LIFETIME))" \
                  '{iat:$iat,exp:$exp,iss:$iss}')" \
    || die 3 "no puedo construir el payload"

  input="$(printf '%s' "$header" | b64url).$(printf '%s' "$payload" | b64url)"
  sig="$(printf '%s' "$input" | "$OPENSSL" dgst -sha256 -sign "$KEY_FILE" -binary 2>/dev/null | b64url)" \
    || die 3 "no puedo firmar el JWT (¿la clave no es RSA en PEM?)"
  [ -n "$sig" ] || die 3 "firma vacía"

  printf '%s.%s' "$input" "$sig"
}

api() { # api <method> <path> [jwt]
  local method="$1" path="$2" jwt="${3:-}"
  curl -sS --fail-with-body -X "$method" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "Authorization: Bearer $jwt" \
    --max-time 20 \
    "$API$path"
}

# ── caché ───────────────────────────────────────────────────────────────────
cache_read() {
  [ -r "$CACHE_FILE" ] || return 1
  local tok exp now
  tok="$(sed -n 's/^token=//p' "$CACHE_FILE" 2>/dev/null)"
  exp="$(sed -n 's/^expires_at=//p' "$CACHE_FILE" 2>/dev/null)"
  [ -n "$tok" ] && [ -n "$exp" ] || return 1
  now="$(date -u +%s)"
  [ "$exp" -gt "$((now + MIN_TTL))" ] 2>/dev/null || return 1
  printf '%s' "$tok"
}

cache_write() { # cache_write <token> <epoch>
  local dir; dir="$(dirname "$CACHE_FILE")"
  mkdir -p "$dir" 2>/dev/null || return 0
  ( umask 077; printf 'token=%s\nexpires_at=%s\n' "$1" "$2" > "$CACHE_FILE" ) 2>/dev/null || true
}

# ── acuñado ─────────────────────────────────────────────────────────────────
mint_token() {
  local jwt resp token expires_at exp_epoch now
  jwt="$(build_jwt)" || exit $?

  if [ -z "$INSTALLATION_ID" ]; then
    resp="$(api GET /app/installations "$jwt")" \
      || die 5 "GET /app/installations falló (¿App ID y clave son de la misma App?)"
    INSTALLATION_ID="$(printf '%s' "$resp" | jq -r --arg owner "$OWNER" '
        (map(select(.account.login == $owner))[0].id)
        // (if length == 1 then .[0].id else empty end)
        // empty' 2>/dev/null)"
    if [ -z "$INSTALLATION_ID" ]; then
      local cuenta
      cuenta="$(printf '%s' "$resp" | jq -r '[.[].account.login] | join(",")' 2>/dev/null)"
      die 4 "no hay instalación única para '$OWNER' (instalaciones vistas: ${cuenta:-ninguna})"
    fi
  fi

  resp="$(api POST "/app/installations/$INSTALLATION_ID/access_tokens" "$jwt")" \
    || die 5 "POST /app/installations/$INSTALLATION_ID/access_tokens falló"

  token="$(printf '%s' "$resp" | jq -r '.token // empty')"
  expires_at="$(printf '%s' "$resp" | jq -r '.expires_at // empty')"
  [ -n "$token" ] || die 5 "la respuesta no trae token"

  case "$token" in
    ghs_*) : ;;
    *) die 6 "el token no tiene el prefijo esperado de instalación (ghs_)" ;;
  esac

  now="$(date -u +%s)"
  exp_epoch="$(date -u -d "$expires_at" +%s 2>/dev/null)" \
    || die 6 "no puedo interpretar expires_at='$expires_at'"
  [ "$exp_epoch" -gt "$((now + MIN_TTL))" ] \
    || die 6 "el token caduca demasiado pronto ($((exp_epoch - now))s < ${MIN_TTL}s)"

  cache_write "$token" "$exp_epoch"
  printf '%s' "$token"
}

get_token() {
  local cached
  if cached="$(cache_read)"; then printf '%s' "$cached"; return 0; fi
  # Sin lock: acuñar es idempotente y las escrituras son atómicas. Dos procesos
  # simultáneos (timer + git) hacen como mucho dos llamadas de más.
  mint_token
}

# Escritura atómica que respeta el symlink de sops-nix: se escribe al lado, se
# borra el enlace y se mueve el temporal — nunca se trunca el fichero del store.
write_file() { # write_file <ruta> <contenido>
  local target="$1" content="$2" dir tmp
  dir="$(dirname "$target")"
  mkdir -p "$dir" || die 7 "no puedo crear $dir"
  tmp="$(mktemp "$dir/.${target##*/}.XXXXXX")" || die 7 "mktemp en $dir falló"
  if ! ( umask 077; printf '%s' "$content" > "$tmp" ); then
    rm -f "$tmp"; die 7 "no puedo escribir $tmp"
  fi
  chmod 600 "$tmp" || { rm -f "$tmp"; die 7 "chmod 600 falló"; }
  rm -f "$target" || { rm -f "$tmp"; die 7 "no puedo reemplazar $target"; }
  mv -f "$tmp" "$target" || { rm -f "$tmp"; die 7 "no puedo mover a $target"; }
}

do_write() {
  local token
  token="$(get_token)" || exit $?
  # Dos fases: validar el token ANTES de tocar nada. Un fallo de red o de
  # permisos no debe dejar a los agentes sin credencial válida.
  write_file "$CRED_FILE" "https://x-access-token:${token}@github.com
https://dummyuser:__GITEA_TOKEN__@git.asealab.lan
" || exit $?
  write_file "$HOSTS_FILE" "github.com:
    users:
        DelPozoAmoAndres:
            oauth_token: ${token}
    oauth_token: ${token}
    user: DelPozoAmoAndres
" || exit $?
  log "credenciales materializadas (caducan en <1h; el timer las renueva)"
}

do_git_credential() {
  local action="${2:-}" line token
  # git pasa la operación como argumento cuando el helper se declara con `!`;
  # si no viene, se acepta también en la descripción de stdin.
  if [ -z "$action" ]; then
    while IFS= read -r line; do
      case "$line" in
        action=*) action="${line#action=}" ;;
      esac
    done
  fi
  case "$action" in
    store|erase) exit 0 ;;   # no hay estado que guardar
    *)
      token="$(get_token)" || exit $?
      printf 'username=x-access-token\npassword=%s\n' "$token"
      ;;
  esac
}

case "$MODE" in
  print) get_token; echo ;;
  write) do_write ;;
  git)   do_git_credential "$@" ;;
esac
