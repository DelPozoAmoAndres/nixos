#!/usr/bin/env bash
# GEC-1315 — materializa ~/.ssh/config si home-manager lo ha vuelto a enlazar
# al nix store.
#
# MISMO mecanismo que home.activation.sshConfigRealFile (commit e5ad974), pero
# SIN necesidad de root: es lo que corre el timer de usuario de abajo entre
# arranque y arranque, hasta que el board ejecute el `nixos-rebuild switch` que
# deja el fix activo de forma permanente.
#
# POR QUÉ HACE FALTA (medido 2026-12-05, arranque 13:59:59 CET):
#   la activación de home-manager de CADA arranque vuelve a crear
#   ~/.ssh/config -> /nix/store/<gen>-home-manager-files/.ssh/config
#   (fichero del store root:root 444). En el sandbox de los agentes (user
#   namespace sin uid 0 mapeado) ese owner se ve `nobody` (65534) y OpenSSH
#   rechaza el fichero con:
#       Bad owner or permissions on /home/pozito/.ssh/config
#   ⇒ TODOS los agentes pierden `ssh oracle`.
#
# Instalado (usuario, no root) por GEC-1315:
#   ~/.config/systemd/user/gec-1315-ssh-config-materialize.service
#   ~/.config/systemd/user/gec-1315-ssh-config-materialize.timer
#
# Desinstalar (cuando el switch ya aplique e5ad974):
#   systemctl --user disable --now gec-1315-ssh-config-materialize.timer
#   rm -f ~/.config/systemd/user/gec-1315-ssh-config-materialize.{service,timer}
#
# Salidas: 0 = ya estaba bien o acabamos de arreglarlo
#          2 = no existe ~/.ssh/config (no inventamos contenido)
#          3 = error al materializar

set -uo pipefail

cfg="${HOME}/.ssh/config"

if [ -L "$cfg" ]; then
  tmp="${cfg}.gec1315"
  # cat sigue el symlink y copia el contenido del store; rm borra SOLO el
  # enlace, nunca el fichero del store.
  if ! cat "$cfg" > "$tmp" 2>/dev/null || ! rm -f "$cfg" || ! mv "$tmp" "$cfg"; then
    rm -f "$tmp" 2>/dev/null
    echo "gec-1315: ERROR materializando $cfg" >&2
    exit 3
  fi
  chmod 600 "$cfg"
  echo "gec-1315: symlink -> fichero real ($(stat -c '%a %s' "$cfg"))"
  exit 0
fi

if [ -f "$cfg" ]; then
  [ "$(stat -c '%a' "$cfg")" = "600" ] || chmod 600 "$cfg"
  echo "gec-1315: ya es fichero real ($(stat -c '%a' "$cfg"))"
  exit 0
fi

echo "gec-1315: no existe $cfg — nada que materializar" >&2
exit 2
