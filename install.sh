#!/usr/bin/env bash
# Instala minipc-provision desde el ultimo release y lo ejecuta.
set -euo pipefail

REPO="TU_USUARIO/minipc"
BASE_URL="${MINIPC_URL:-https://github.com/$REPO/releases/latest/download}"
DEST="${MINIPC_DEST:-/usr/local/sbin/minipc-provision}"

# Todo va en una funcion: si la descarga se corta, no se ejecuta nada a medias.
main() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Ejecuta el instalador como root o con sudo." >&2
    exit 1
  fi
  if ! { : < /dev/tty; } 2>/dev/null; then
    echo "Hace falta una terminal interactiva (por SSH, usa ssh -t)." >&2
    exit 1
  fi

  local tmp
  tmp="$(mktemp)"
  echo "==> Descargando minipc-provision..."
  if ! curl -fsSL --retry 3 -o "$tmp" "$BASE_URL/minipc-provision.sh" || ! bash -n "$tmp"; then
    rm -f "$tmp"
    echo "ERROR: la descarga fallo o el archivo esta danado. No se instalo nada." >&2
    exit 1
  fi
  install -m 755 "$tmp" "$DEST"
  rm -f "$tmp"
  echo "==> Instalado en $DEST"

  # Con "curl | bash" la entrada es la descarga; las preguntas van al teclado.
  exec "$DEST" "$@" < /dev/tty
}

main "$@"
