#!/usr/bin/env bash
# GEC-1315 — validación de ~/.ssh/config para antes/después de un
# `nixos-rebuild switch`.
#
# Firma del fallo que busca (todos los agentes pierden `ssh oracle`):
#     Bad owner or permissions on /home/pozito/.ssh/config
#
# Causa: home-manager enlaza ~/.ssh/config hacia /nix/store (root:root, 444).
# En el sandbox donde corren los agentes (user namespace que NO mapea uid 0)
# ese owner se ve como `nobody` (65534) y OpenSSH rechaza el fichero.
#
# Uso:
#   scripts/verify-ssh-config.sh              # valida ~/.ssh/config (real)
#   scripts/verify-ssh-config.sh <ruta>       # valida otra ruta, p. ej. la que
#                                             # instala un switch:
#   #   /nix/store/<gen>-home-manager-files/.ssh/config   → debe salir ROJO
#
# Sale 0 = VERDE, 1 = ROJO.

set -uo pipefail

TARGET="${1:-$HOME/.ssh/config}"
RED=0
ok()  { printf '  OK   %s\n' "$*"; }
bad() { printf '  ROJO %s\n' "$*"; RED=1; }

printf '== GEC-1315 verify-ssh-config ==\ntarget: %s\n' "$TARGET"

resolved="$(readlink -f -- "$TARGET" 2>/dev/null || true)"
if [ -z "$resolved" ] || [ ! -e "$resolved" ]; then
  bad "no existe o no se puede resolver: $TARGET"
  printf 'RESULTADO: ROJO\n'
  exit 1
fi
ok "resuelve a: $resolved"

# 1) Estructural: nada de ~/.ssh/config debe caer dentro del nix store.
#    Un symlink al store depende del mapeo de uid: en el sandbox de los agentes
#    (uid 0 sin mapear) el owner se ve `nobody` y OpenSSH lo rechaza.
case "$resolved" in
  /nix/store/*)
    bad "cae dentro del nix store: el owner que ve el proceso no es fiable"
    bad "  (root del store se ve nobody/65534 en el sandbox de agentes)"
    ;;
  *)
    ok "está fuera del nix store"
    ;;
esac

# 2) Owner y permisos tal y como los ve ESTE proceso.
owner="$(stat -c %u "$resolved" 2>/dev/null)"
mode="$(stat -c %a "$resolved" 2>/dev/null)"
me="$(id -u)"
if [ "$owner" = "0" ] || [ "$owner" = "$me" ]; then
  ok "owner=$owner (root o yo=$me)"
else
  bad "owner=$owner (ni 0 ni $me) -> OpenSSH: Bad owner or permissions"
fi

if [ "$(( 8#$mode & 8#022 ))" -ne 0 ]; then
  bad "mode=$mode: grupo o otros pueden escribir el fichero"
else
  ok "mode=$mode"
fi

# 3) Funcional: ¿OpenSSH acepta de verdad la config por defecto?
if [ "$TARGET" = "$HOME/.ssh/config" ]; then
  err="$(ssh -G oracle 2>&1 >/dev/null || true)"
  if printf '%s' "$err" | grep -q 'Bad owner or permissions'; then
    bad "ssh -G oracle rechaza la config: $(printf '%s' "$err" | head -1)"
  else
    ok "ssh -G oracle parsea la config (sin 'Bad owner or permissions')"
  fi
else
  printf '  --   ruta simulada: no se ejecuta ssh -G\n'
fi

if [ "$RED" -eq 0 ]; then
  printf 'RESULTADO: VERDE — ssh oracle funciona\n'
  exit 0
fi
printf 'RESULTADO: ROJO — ssh oracle FALLARIA para todos los agentes\n'
exit 1
