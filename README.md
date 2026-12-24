# MiniPC Provisioner

Prepara un mini PC con Debian 12 o Ubuntu 24.04 LTS: Docker, firewall, Tailscale, backups cifrados y apps a elección (n8n, Jellyfin, Immich, Paperless-ngx, Odoo, Nextcloud, Xibo y Frigate).

## Instalar

```bash
curl -fsSL https://github.com/TU_USUARIO/minipc/releases/latest/download/install.sh | sudo bash
```

Si el equipo no tiene `curl`: `sudo apt-get update && sudo apt-get install -y curl`. En Debian sin `sudo`, ejecutá el comando como root y quitá `sudo`.

## Después de instalar

| Comando | Qué hace |
| --- | --- |
| `sudo minipc-provision` | Instala o agrega apps, sin pisar las existentes |
| `sudo minipc-provision backup` | Configura los backups en USB, nube o ambos |
| `sudo minipc-provision webhooks` | Publica los webhooks de n8n en internet |
| `sudo minipc-provision recuperar` | Conecta un backup existente en un equipo nuevo |
| `sudo minipc-backup list` | Muestra las copias disponibles |

Para actualizar el script, repetí el comando de instalación.

## Publicar una versión

```bash
git add -A && git commit -m "Descripción del cambio" && git push
gh release create v1.0.1 install.sh minipc-provision.sh --generate-notes
```

Los equipos descargan el último release, no lo que esté en `main`.

## Seguridad

No subas contraseñas, claves de Tailscale, credenciales de la nube ni archivos `.env`. El script las pide o las genera en cada equipo.
