#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# MiniPC Provisioner (Debian 12 / Ubuntu 24.04 LTS)
#
# Modelo de acceso:
#   - Aplicaciones (n8n, Jellyfin, Odoo, etc.): LAN + Tailscale
#   - Administracion (Dozzle, Beszel Agent):    solo Tailscale
#
# Se puede volver a ejecutar: no pisa stacks, configuraciones ni passwords
# existentes.
#
# Uso:
#   minipc-provision.sh            instalacion completa
#   minipc-provision.sh backup     solo configurar backups
#   minipc-provision.sh recuperar  conectar un backup existente en un equipo nuevo
#   minipc-provision.sh webhooks   solo publicar webhooks de n8n en internet
# ==============================================================================

if [[ "${EUID}" -ne 0 ]]; then
  echo "Ejecuta este script como root o con sudo." >&2
  exit 1
fi

STACK_ROOT="${STACK_ROOT:-/opt/minipc-stack}"
LOG_FILE="${LOG_FILE:-/var/log/minipc-provision.log}"

# Versiones fijas (revisadas en dic-2026). Actualizalas a proposito y con backup.
DOZZLE_TAG="v11.6.6"
BESZEL_TAG="0.21.2"
N8N_TAG="3.7.6"
JELLYFIN_TAG="12.4"
IMMICH_TAG="v4.0.1"
PAPERLESS_TAG="3.6.3"
ODOO_TAG="18.0"
NEXTCLOUD_TAG="34-apache"
XIBO_TAG="release-4.5.6"
XIBO_XMR_TAG="1.5"
FRIGATE_TAG="0.18.4"

install -d -m 700 "$STACK_ROOT"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

TZ_NAME="America/Argentina/Buenos_Aires"
LAN_IP=""
TS_IP=""
TS_NAME=""

require_cmd() { command -v "$1" >/dev/null 2>&1; }

prompt_default() {
  local prompt="$1" default="$2" var
  read -r -p "$prompt [$default]: " var
  echo "${var:-$default}"
}

# El texto muestra siempre que pasa al apretar Enter: [S/n] o [s/N].
prompt_yn() {
  local prompt="$1" default="${2:-N}" hint="s/N" ans
  if [[ "$default" == "S" ]]; then hint="S/n"; fi
  read -r -p "$prompt [$hint]: " ans
  ans="${ans:-$default}"
  [[ "$ans" =~ ^[sSyY]$ ]]
}

gen_secret() { openssl rand -hex 24; }

# ------------------------------------------------------------------------------
# 1. Sistema base, identidad y firewall del host
# ------------------------------------------------------------------------------
set_node_hostname() {
  local current new
  current="$(hostname)"
  while true; do
    new="$(prompt_default "Hostname del nodo (ej. cliente-norte)" "$current")"
    if [[ "$new" == "$current" || "$new" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
      break
    fi
    echo "Hostname invalido: usa solo letras, numeros y guiones."
  done
  if [[ "$new" == "$current" ]]; then return 0; fi

  hostnamectl set-hostname "$new"
  if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $new/" /etc/hosts
  else
    echo "127.0.1.1 $new" >> /etc/hosts
  fi
}

reset_clone_identity() {
  echo "Si este equipo se clono de una imagen, comparte claves SSH, machine-id"
  echo "y sesion de Tailscale con el original. NO lo hagas conectado por Tailscale."
  if ! prompt_yn "Es un clon? Regenerar su identidad" "N"; then return 0; fi

  rm -f /etc/ssh/ssh_host_*
  ssh-keygen -A
  systemctl restart ssh

  rm -f /etc/machine-id /var/lib/dbus/machine-id
  systemd-machine-id-setup
  ln -sf /etc/machine-id /var/lib/dbus/machine-id

  if [[ -d /var/lib/tailscale ]]; then
    systemctl stop tailscaled || true
    rm -f /var/lib/tailscale/tailscaled.state
    systemctl start tailscaled || true
  fi
  echo "Identidad regenerada. Reinicia el equipo al terminar."
}

base_system_setup() {
  echo "==> Actualizando sistema y paquetes base..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y
  apt-get install -y curl git htop ca-certificates gnupg lsb-release ufw jq \
    openssl openssh-server iptables iproute2 unattended-upgrades

  set_node_hostname
  reset_clone_identity
  TZ_NAME="$(prompt_default "Timezone" "$TZ_NAME")"

  # Sin "ufw reset": se conservan las reglas que ya tenga el equipo.
  echo "==> Configurando UFW (protege servicios del host, no contenedores)..."
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow OpenSSH
  ufw --force enable
}

# ------------------------------------------------------------------------------
# 2. Docker + firewall de contenedores + CasaOS (opcional)
# ------------------------------------------------------------------------------
install_docker() {
  if ! require_cmd docker; then
    echo "==> Instalando Docker Engine..."
    curl -fsSL https://get.docker.com | sh
  else
    echo "==> Docker ya instalado."
  fi
  if ! docker compose version >/dev/null 2>&1; then
    echo "ERROR: falta el plugin 'docker compose' v2. Instala Docker desde el repo oficial." >&2
    exit 1
  fi

  if [[ ! -f /etc/docker/daemon.json ]]; then
    mkdir -p /etc/docker
    cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
    chmod 644 /etc/docker/daemon.json
    systemctl restart docker
  else
    echo "AVISO: /etc/docker/daemon.json ya existe; verifica que tenga rotacion de logs."
  fi
  systemctl enable --now docker
}

# Docker esquiva UFW, por eso el filtro va en DOCKER-USER. Se recalcula en cada
# arranque: el equipo puede prepararse en una red e instalarse en otra.
install_container_firewall() {
  echo "==> Instalando firewall de contenedores (LAN + Tailscale)..."
  cat > /usr/local/sbin/minipc-firewall <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
lan_if="$(ip -4 route show default | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
[[ -n "$lan_if" ]] || { echo "Sin ruta por defecto; reintento."; exit 1; }
mapfile -t lan_nets < <(ip -4 route show dev "$lan_if" proto kernel scope link | awk '{print $1}' | sort -u)
[[ "${#lan_nets[@]}" -gt 0 ]] || { echo "Sin red LAN en $lan_if; reintento."; exit 1; }

iptables -N DOCKER-USER 2>/dev/null || true
iptables -N MINIPC 2>/dev/null || true
iptables -F MINIPC
iptables -A MINIPC -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
for net in "${lan_nets[@]}"; do
  iptables -A MINIPC -i "$lan_if" -s "$net" -j RETURN
done
iptables -A MINIPC -i "$lan_if" -j DROP
# Lo que no entra por la LAN (tailscale0, redes de Docker) sigue su curso.
iptables -C DOCKER-USER -j MINIPC 2>/dev/null || iptables -I DOCKER-USER 1 -j MINIPC
echo "Contenedores accesibles desde ${lan_nets[*]} ($lan_if) y Tailscale."
EOF
  chmod 755 /usr/local/sbin/minipc-firewall

  cat > /etc/systemd/system/minipc-firewall.service <<'EOF'
[Unit]
Description=Limita los puertos de Docker a LAN y Tailscale
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/minipc-firewall
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target docker.service
EOF
  chmod 644 /etc/systemd/system/minipc-firewall.service
  systemctl daemon-reload
  systemctl enable minipc-firewall.service
  systemctl restart minipc-firewall.service
}

install_casaos() {
  if ! prompt_yn "Instalar CasaOS en el host?" "N"; then return 0; fi
  curl -fsSL https://get.casaos.io | bash
  local lan_if net
  lan_if="$(ip -4 route show default | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
  net="$(ip -4 route show dev "$lan_if" proto kernel scope link | awk 'NR==1 {print $1}')"
  ufw allow from "$net" to any port 80 proto tcp comment 'CasaOS LAN'
  ufw allow in on tailscale0 to any port 80 proto tcp comment 'CasaOS Tailscale'
}

# ------------------------------------------------------------------------------
# 3. Tailscale
# ------------------------------------------------------------------------------
setup_tailscale() {
  if ! require_cmd tailscale; then
    echo "==> Instalando Tailscale..."
    curl -fsSL https://tailscale.com/install.sh | sh
  fi

  if tailscale ip -4 >/dev/null 2>&1; then
    echo "==> Tailscale ya conectado."
  else
    local ts_key ts_tags key_file
    read -r -s -p "Tailscale Auth Key (dejar vacio para omitir): " ts_key
    echo ""
    if [[ -n "$ts_key" ]]; then
      ts_tags="$(prompt_default "Tags ACL (ej. tag:cliente, o vacio)" "")"
      # Por archivo, para que la clave no aparezca en la lista de procesos.
      key_file="$(mktemp)"
      printf '%s' "$ts_key" > "$key_file"
      local args=(--auth-key="file:$key_file" --ssh)
      if [[ -n "$ts_tags" ]]; then args+=(--advertise-tags="$ts_tags"); fi
      if ! tailscale up "${args[@]}"; then
        rm -f "$key_file"
        echo "ERROR: no se pudo conectar Tailscale." >&2
        exit 1
      fi
      rm -f "$key_file"
    fi
  fi
}

detect_addresses() {
  LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)"
  TS_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  if [[ -n "$TS_IP" ]]; then
    TS_NAME="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // "" | rtrimstr(".")' || true)"
  fi
}

# ------------------------------------------------------------------------------
# 4. Administracion (Dozzle + Beszel Agent): solo Tailscale
# ------------------------------------------------------------------------------
deploy_admin_stack() {
  local dir="$STACK_ROOT/admin"
  umask 077  # recien aca: antes romperia los permisos de los repos de apt
  mkdir -p "$dir"

  if [[ ! -f "$dir/docker-compose.yml" ]]; then
    local beszel_key
    beszel_key="$(prompt_default "BESZEL_KEY publica (vacio para omitir agente)" "")"
    cat > "$dir/docker-compose.yml" <<EOF
name: admin
services:
  dozzle:
    image: amir20/dozzle:${DOZZLE_TAG}
    container_name: dozzle
    restart: unless-stopped
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    ports:
      - "127.0.0.1:8888:8080"
EOF
    if [[ -n "$beszel_key" ]]; then
      cat >> "$dir/docker-compose.yml" <<EOF

  beszel-agent:
    image: henrygd/beszel-agent:${BESZEL_TAG}
    container_name: beszel-agent
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./beszel_agent_data:/var/lib/beszel-agent
      - /var/run/docker.sock:/var/run/docker.sock:ro
    environment:
      LISTEN: "45876"
      KEY: "${beszel_key}"
EOF
      ufw allow in on tailscale0 to any port 45876 proto tcp comment 'Beszel Agent'
    fi
  fi

  docker compose -f "$dir/docker-compose.yml" up -d

  if [[ -n "$TS_IP" ]]; then
    tailscale serve --bg --http=8888 localhost:8888 ||
      echo "AVISO: no se pudo publicar Dozzle en Tailscale; usa un tunel SSH."
  else
    echo "Dozzle quedo solo en localhost. Tunel: ssh -L 8888:localhost:8888 usuario@${LAN_IP:-equipo}"
  fi
}

# ------------------------------------------------------------------------------
# 5. Perfiles (LAN + Tailscale)
# ------------------------------------------------------------------------------

# Agrega la GPU solo si el equipo la tiene.
write_gpu_override() {
  local dir="$1" service="$2"
  if [[ ! -d /dev/dri ]]; then
    echo "AVISO: no hay /dev/dri; $service queda sin aceleracion por hardware."
    return 0
  fi
  cat > "$dir/docker-compose.override.yml" <<EOF
services:
  ${service}:
    devices:
      - /dev/dri:/dev/dri
EOF
}

write_n8n() {
  local dir="$1" host
  host="$(prompt_default "IP o nombre para las URLs de n8n" "${TS_NAME:-${LAN_IP:-localhost}}")"
  cat > "$dir/.env" <<EOF
N8N_HOST=${host}
N8N_WEBHOOK_URL=http://${host}:5678/
N8N_ENCRYPTION_KEY=$(gen_secret)
GENERIC_TIMEZONE=${TZ_NAME}
TZ=${TZ_NAME}
N8N_SECURE_COOKIE=false
EOF
  cat > "$dir/docker-compose.yml" <<EOF
name: n8n
services:
  n8n:
    image: n8nio/n8n:${N8N_TAG}
    container_name: n8n
    restart: unless-stopped
    env_file: .env
    ports:
      - "5678:5678"
    volumes:
      - n8n_data:/home/node/.n8n
volumes:
  n8n_data:
EOF
}

write_jellyfin() {
  local dir="$1" media
  media="$(prompt_default "Ruta de biblioteca multimedia" "/mnt/media")"
  install -d -m 755 "$media"
  write_gpu_override "$dir" jellyfin
  cat > "$dir/docker-compose.yml" <<EOF
name: jellyfin
services:
  jellyfin:
    image: jellyfin/jellyfin:${JELLYFIN_TAG}
    container_name: jellyfin
    restart: unless-stopped
    ports:
      - "8096:8096"
    environment:
      TZ: "${TZ_NAME}"
    volumes:
      - jellyfin_config:/config
      - jellyfin_cache:/cache
      - "${media}:/media:ro"
volumes:
  jellyfin_config:
  jellyfin_cache:
EOF
}

# Usa el compose oficial de la version fijada: Postgres y Valkey van a juego.
write_immich() {
  local dir="$1" upload
  upload="$(prompt_default "Ruta de fotos/videos" "/mnt/immich-library")"
  install -d -m 755 "$upload"
  curl -fsSL -o "$dir/docker-compose.yml.tmp" \
    "https://raw.githubusercontent.com/immich-app/immich/${IMMICH_TAG}/docker/docker-compose.yml"
  cat > "$dir/.env" <<EOF
UPLOAD_LOCATION=${upload}
DB_DATA_LOCATION=./postgres
TZ=${TZ_NAME}
IMMICH_VERSION=${IMMICH_TAG}
DB_PASSWORD=$(gen_secret)
DB_USERNAME=postgres
DB_DATABASE_NAME=immich
EOF
  write_gpu_override "$dir" immich-server
  mv "$dir/docker-compose.yml.tmp" "$dir/docker-compose.yml"
}

write_paperless() {
  local dir="$1" consume
  consume="$(prompt_default "Carpeta de entrada de documentos" "/mnt/paperless/consume")"
  install -d -m 775 -o 1000 -g 1000 "$consume" "$dir/export"
  cat > "$dir/.env" <<EOF
PAPERLESS_SECRET_KEY=$(gen_secret)
PAPERLESS_TIME_ZONE=${TZ_NAME}
PAPERLESS_OCR_LANGUAGE=spa+eng
PAPERLESS_REDIS=redis://broker:6379
PAPERLESS_DBENGINE=sqlite
USERMAP_UID=1000
USERMAP_GID=1000
EOF
  cat > "$dir/docker-compose.yml" <<EOF
name: paperless
services:
  broker:
    image: docker.io/valkey/valkey:9-alpine
    container_name: paperless_broker
    restart: unless-stopped
    volumes:
      - redisdata:/data

  webserver:
    image: ghcr.io/paperless-ngx/paperless-ngx:${PAPERLESS_TAG}
    container_name: paperless_web
    restart: unless-stopped
    depends_on:
      - broker
    env_file: .env
    ports:
      - "8000:8000"
    volumes:
      - paperless_data:/usr/src/paperless/data
      - paperless_media:/usr/src/paperless/media
      - ./export:/usr/src/paperless/export
      - "${consume}:/usr/src/paperless/consume"
volumes:
  redisdata:
  paperless_data:
  paperless_media:
EOF
}

write_odoo() {
  local dir="$1" master
  master="$(gen_secret)"
  echo "DB_PASSWORD=$(gen_secret)" > "$dir/.env"
  echo "$master" > "$dir/MASTER_PASSWORD.txt"
  install -d -m 755 "$dir/config" "$dir/addons"
  cat > "$dir/config/odoo.conf" <<EOF
[options]
addons_path = /mnt/extra-addons
data_dir = /var/lib/odoo
admin_passwd = ${master}
EOF
  # Lo lee el usuario odoo del contenedor; la carpeta padre es 700 en el host.
  chmod 644 "$dir/config/odoo.conf"
  cat > "$dir/docker-compose.yml" <<EOF
name: odoo
services:
  db:
    image: postgres:16-alpine
    container_name: odoo_db
    restart: unless-stopped
    environment:
      POSTGRES_DB: postgres
      POSTGRES_USER: odoo
      POSTGRES_PASSWORD: \${DB_PASSWORD}
    volumes:
      - odoo_pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U odoo -d postgres"]
      interval: 10s
      retries: 10

  web:
    image: odoo:${ODOO_TAG}
    container_name: odoo_web
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
    ports:
      - "8069:8069"
    environment:
      HOST: db
      USER: odoo
      PASSWORD: \${DB_PASSWORD}
    volumes:
      - odoo_webdata:/var/lib/odoo
      - ./config:/etc/odoo
      - ./addons:/mnt/extra-addons
volumes:
  odoo_pgdata:
  odoo_webdata:
EOF
  echo "Clave maestra de Odoo (crear/borrar bases): $dir/MASTER_PASSWORD.txt"
}

write_nextcloud() {
  local dir="$1" domains
  domains="localhost $(hostname) $(hostname).local ${LAN_IP} ${TS_IP} ${TS_NAME}"
  domains="$(xargs <<< "$domains")"
  cat > "$dir/.env" <<EOF
DB_PASSWORD=$(gen_secret)
ADMIN_PASSWORD=$(gen_secret)
TRUSTED_DOMAINS="${domains}"
EOF
  cat > "$dir/docker-compose.yml" <<EOF
name: nextcloud
services:
  db:
    image: postgres:17-alpine
    container_name: nextcloud_db
    restart: unless-stopped
    environment:
      POSTGRES_DB: nextcloud
      POSTGRES_USER: nextcloud
      POSTGRES_PASSWORD: \${DB_PASSWORD}
    volumes:
      - nextcloud_db:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U nextcloud"]
      interval: 10s
      retries: 10

  redis:
    image: docker.io/valkey/valkey:9-alpine
    container_name: nextcloud_redis
    restart: unless-stopped

  app:
    image: nextcloud:${NEXTCLOUD_TAG}
    container_name: nextcloud_app
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_started
    ports:
      - "8080:80"
    environment:
      POSTGRES_HOST: db
      POSTGRES_DB: nextcloud
      POSTGRES_USER: nextcloud
      POSTGRES_PASSWORD: \${DB_PASSWORD}
      REDIS_HOST: redis
      NEXTCLOUD_ADMIN_USER: admin
      NEXTCLOUD_ADMIN_PASSWORD: \${ADMIN_PASSWORD}
      NEXTCLOUD_TRUSTED_DOMAINS: \${TRUSTED_DOMAINS}
    volumes:
      - nextcloud_data:/var/www/html

  cron:
    image: nextcloud:${NEXTCLOUD_TAG}
    container_name: nextcloud_cron
    restart: unless-stopped
    entrypoint: /cron.sh
    depends_on:
      - app
    volumes:
      - nextcloud_data:/var/www/html
volumes:
  nextcloud_db:
  nextcloud_data:
EOF
  echo "Nextcloud: usuario 'admin', password en $dir/.env (ADMIN_PASSWORD)."
}

write_signage() {
  local dir="$1"
  cat > "$dir/.env" <<EOF
MYSQL_PASSWORD=$(gen_secret)
CMS_SERVER_NAME=${LAN_IP:-localhost}
EOF
  cat > "$dir/docker-compose.yml" <<EOF
name: signage
services:
  cms-db:
    image: mysql:8.4
    container_name: signage_db
    restart: unless-stopped
    environment:
      MYSQL_DATABASE: cms
      MYSQL_USER: cms
      MYSQL_RANDOM_ROOT_PASSWORD: "yes"
      MYSQL_PASSWORD: \${MYSQL_PASSWORD}
    volumes:
      - signage_db:/var/lib/mysql

  cms-xmr:
    image: ghcr.io/xibosignage/xibo-xmr:${XIBO_XMR_TAG}
    container_name: signage_xmr
    restart: unless-stopped
    ports:
      - "9505:9505"

  cms-memcached:
    image: memcached:alpine
    container_name: signage_memcached
    command: memcached -m 15
    restart: unless-stopped

  cms-quickchart:
    image: ianw/quickchart
    container_name: signage_quickchart
    restart: unless-stopped

  cms-web:
    image: ghcr.io/xibosignage/xibo-cms:${XIBO_TAG}
    container_name: signage_cms
    restart: unless-stopped
    depends_on:
      - cms-db
      - cms-xmr
      - cms-memcached
    ports:
      - "8082:80"
    environment:
      CMS_SERVER_NAME: \${CMS_SERVER_NAME}
      MYSQL_HOST: cms-db
      MYSQL_DATABASE: cms
      MYSQL_USER: cms
      MYSQL_PASSWORD: \${MYSQL_PASSWORD}
      XMR_HOST: cms-xmr
      CMS_USE_MEMCACHED: "true"
      MEMCACHED_HOST: cms-memcached
    volumes:
      - signage_library:/var/www/cms/library
      - signage_custom:/var/www/cms/custom
      - signage_backup:/var/www/backup
      - signage_userscripts:/var/www/cms/web/userscripts
      - signage_cacerts:/var/www/cms/ca-certs
volumes:
  signage_db:
  signage_library:
  signage_custom:
  signage_backup:
  signage_userscripts:
  signage_cacerts:
EOF
  echo "Xibo: cambia YA el password inicial del CMS al entrar por primera vez."
}

write_frigate() {
  local dir="$1" rec
  rec="$(prompt_default "Ruta de grabaciones NVR" "/mnt/frigate")"
  install -d -m 755 "$rec" "$dir/config"
  write_gpu_override "$dir" frigate
  # Frigate crea su config.yml. El puerto 5000 (sin login) no se publica.
  cat > "$dir/docker-compose.yml" <<EOF
name: frigate
services:
  frigate:
    image: ghcr.io/blakeblackshear/frigate:${FRIGATE_TAG}
    container_name: frigate
    restart: unless-stopped
    stop_grace_period: 30s
    shm_size: "512m"
    ports:
      - "8971:8971"
    environment:
      TZ: "${TZ_NAME}"
    volumes:
      - ./config:/config
      - "${rec}:/media/frigate"
    tmpfs:
      - /tmp/cache:size=1000m
EOF
  echo "Frigate: password inicial con 'docker logs frigate 2>&1 | grep -i password'."
}

deploy_profile() {
  local profile="$1" dir="$STACK_ROOT/$1"
  umask 077
  mkdir -p "$dir"

  if [[ -f "$dir/docker-compose.yml" ]]; then
    echo "==> $profile ya existe: conservo su configuracion."
  elif [[ -f "$dir/.env" ]]; then
    echo "ERROR: hay un $dir/.env sin docker-compose.yml. Revisalo antes de seguir," >&2
    echo "porque regenerarlo cambiaria passwords de bases existentes." >&2
    return 1
  else
    echo "==> Configurando $profile..."
    "write_$profile" "$dir"
  fi
  (cd "$dir" && docker compose up -d)
}

# ------------------------------------------------------------------------------
# 6. Webhooks de n8n desde internet (Tailscale Funnel)
# ------------------------------------------------------------------------------
set_env() {
  local file="$1" key="$2" value="$3"
  sed -i "/^${key}=/d" "$file"
  echo "${key}=${value}" >> "$file"
}

# Publica solo las rutas de webhooks y formularios. El editor y la API siguen
# disponibles solo por LAN y Tailscale.
setup_n8n_webhooks() {
  local dir="$STACK_ROOT/n8n" route
  if [[ ! -f "$dir/.env" || ! -f "$dir/docker-compose.yml" ]]; then
    echo "ERROR: no encuentro n8n en $dir (instalado con esta version del script)." >&2
    return 1
  fi
  if [[ -z "$TS_NAME" ]]; then
    echo "ERROR: Funnel necesita Tailscale conectado y MagicDNS activo." >&2
    return 1
  fi

  echo "==> Publicando webhooks de n8n (si Tailscale muestra un link, abrilo para aprobar)..."
  for route in webhook webhook-test webhook-waiting form form-test form-waiting; do
    timeout 300 tailscale funnel --bg --https=443 --set-path="/$route" \
      "http://127.0.0.1:5678/$route" || {
      echo "ERROR: Funnel no quedo activo. Revisa HTTPS y el atributo 'funnel' en las ACL." >&2
      return 1
    }
  done
  # Editor con HTTPS, solo dentro de Tailscale (sirve para credenciales OAuth).
  tailscale serve --bg --https=8443 http://127.0.0.1:5678 || return 1

  sed -i '/^WEBHOOK_URL=/d' "$dir/.env"
  set_env "$dir/.env" N8N_WEBHOOK_URL "https://${TS_NAME}/"
  set_env "$dir/.env" N8N_EDITOR_BASE_URL "https://${TS_NAME}:8443"
  set_env "$dir/.env" N8N_PROXY_HOPS 1
  (cd "$dir" && docker compose up -d) || return 1
  echo "Webhooks publicos: https://${TS_NAME}/webhook/..."
  echo "Editor (Tailscale): https://${TS_NAME}:8443"
}

# ------------------------------------------------------------------------------
# 7. Backups cifrados con restic (USB, nube S3 o ambos)
# ------------------------------------------------------------------------------
BACKUP_ETC="${BACKUP_ETC:-/etc/minipc-backup}"
BACKUP_BIN="${BACKUP_BIN:-/usr/local/sbin/minipc-backup}"
RECOVERY=0

install_backup_tool() {
  apt-get install -y restic sqlite3 rsync
  install -d -m 700 "$BACKUP_ETC" "$BACKUP_ETC/dest.d"
  if [[ ! -f "$BACKUP_ETC/password" ]]; then
    gen_secret > "$BACKUP_ETC/password"
    chmod 600 "$BACKUP_ETC/password"
  fi

  cat > "$BACKUP_BIN" <<'EOF'
#!/usr/bin/env bash
# Uso: minipc-backup run | list | check | restore <usb|nube> <carpeta> [snapshot] | restore-app <app> <carpeta>
set -euo pipefail
umask 077
ETC="${BACKUP_ETC:-/etc/minipc-backup}"
STACK_ROOT="${STACK_ROOT:-/opt/minipc-stack}"
WORK="${BACKUP_WORK:-/var/backups/minipc}"
export RESTIC_PASSWORD_FILE="$ETC/password"
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/var/cache/minipc-restic}"

HEALTHCHECK_URL=""
if [[ -f "$ETC/alert.env" ]]; then
  # shellcheck disable=SC1091
  source "$ETC/alert.env"
fi

ping_health() {
  [[ -n "$HEALTHCHECK_URL" ]] || return 0
  curl -fsS -m 15 --retry 3 -o /dev/null "${HEALTHCHECK_URL%/}$1" || echo "AVISO: fallo el aviso de monitoreo."
}

# Ejecuta restic contra un destino, sin mezclar credenciales entre destinos.
with_dest() (
  set -euo pipefail
  file="$1"; shift
  USB_MOUNT=""
  set -a
  # shellcheck disable=SC1090
  source "$file"
  set +a
  if [[ -n "$USB_MOUNT" ]] && ! mountpoint -q "$USB_MOUNT"; then
    mount "$USB_MOUNT" || { echo "ERROR: el disco USB no esta conectado." >&2; exit 1; }
  fi
  restic "$@"
)

# Copia consistente de las bases sin detener las apps.
dump_databases() {
  rm -rf "$WORK"
  mkdir -p "$WORK/sqlite"
  local errors=0 volumes="$1" src rel
  if [[ -f "$STACK_ROOT/odoo/docker-compose.yml" ]]; then
    docker exec odoo_db pg_dumpall --clean --if-exists -U odoo > "$WORK/odoo.sql" || errors=1
  fi
  if [[ -f "$STACK_ROOT/nextcloud/docker-compose.yml" ]]; then
    docker exec nextcloud_db pg_dumpall --clean --if-exists -U nextcloud > "$WORK/nextcloud.sql" || errors=1
  fi
  if [[ -f "$STACK_ROOT/immich/docker-compose.yml" ]]; then
    docker exec immich_postgres pg_dump --clean --if-exists -U postgres -d immich > "$WORK/immich.sql" || errors=1
  fi
  if [[ -f "$STACK_ROOT/signage/docker-compose.yml" ]]; then
    # shellcheck disable=SC2016
    docker exec signage_db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" exec mysqldump --single-transaction --no-tablespaces -ucms cms' \
      > "$WORK/signage.sql" || errors=1
  fi

  while IFS= read -r -d '' src; do
    [[ "$(head -c 15 "$src")" == "SQLite format 3" ]] || continue
    rel="${src#/}"
    mkdir -p "$WORK/sqlite/$(dirname "$rel")"
    sqlite3 -cmd ".timeout 30000" "$src" ".backup '$WORK/sqlite/$rel'" || errors=1
  done < <(find "$volumes"/n8n_n8n_data "$volumes"/jellyfin_jellyfin_config \
    "$volumes"/paperless_paperless_data "$STACK_ROOT/frigate/config" \
    -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0 2>/dev/null || true)
  return "$errors"
}

run_backup() {
  local volumes failed=0 upload="" file name
  shopt -s nullglob
  local -a dests=("$ETC"/dest.d/*.env)
  [[ "${#dests[@]}" -gt 0 ]] || { echo "ERROR: no hay destinos configurados." >&2; return 1; }

  volumes="$(docker info -f '{{.DockerRootDir}}')/volumes"
  [[ -d "$volumes" ]] || { echo "ERROR: Docker no responde." >&2; return 1; }
  echo "==> Exportando bases de datos..."
  dump_databases "$volumes" || { echo "ERROR: fallo la exportacion de alguna base." >&2; failed=1; }

  local -a paths=("$STACK_ROOT" "$volumes" "$WORK" "$ETC")
  if [[ -f "$STACK_ROOT/immich/.env" ]]; then
    upload="$(sed -n 's/^UPLOAD_LOCATION=//p' "$STACK_ROOT/immich/.env")"
    [[ -z "$upload" ]] || paths+=("$upload")
  fi
  # Las bases en uso se excluyen: se restauran desde los volcados.
  local -a excludes=(
    --exclude "$volumes/odoo_odoo_pgdata" --exclude "$volumes/nextcloud_nextcloud_db"
    --exclude "$volumes/signage_signage_db" --exclude "$STACK_ROOT/immich/postgres"
    --exclude "$volumes/jellyfin_jellyfin_cache" --exclude "$volumes/immich_model-cache"
    --exclude "$volumes/backingFsBlockDev"
  )

  for file in "${dests[@]}"; do
    name="$(basename "$file" .env)"
    echo "==> Backup a $name..."
    if with_dest "$file" backup --tag minipc "${excludes[@]}" "${paths[@]}" &&
      with_dest "$file" forget --tag minipc --group-by host --prune \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 6; then
      if [[ "$(date +%u)" == 7 ]]; then with_dest "$file" check || failed=1; fi
    else
      echo "ERROR: fallo el backup a $name." >&2
      failed=1
    fi
  done
  return "$failed"
}

# --- Restauracion de una app -------------------------------------------------
die() { echo "ERROR: $*" >&2; exit 1; }

wait_for() {
  local _
  for _ in $(seq 60); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

# Verifica que el volcado este completo ANTES de tocar nada.
check_dump() {
  [[ -s "$1" ]] || die "falta $1 en este snapshot; proba con uno anterior."
  tail -n 10 "$1" | grep -c -e "$2" >/dev/null || die "$1 esta incompleto; proba con un snapshot anterior."
}

load_postgres() {
  local container="$1" user="$2" dump="$3" log="$4"
  # Por TCP: durante la inicializacion Postgres solo escucha en el socket.
  wait_for docker exec "$container" pg_isready -h 127.0.0.1 -U "$user" || die "$container no arranca."
  docker exec -i "$container" psql -q -U "$user" -d postgres < "$dump" > "$log" 2>&1 || die "fallo la carga; ver $log"
  # El usuario ya existe y esta en uso: esos dos avisos son esperables.
  if grep -E 'ERROR|FATAL' "$log" | grep -vE 'current user cannot be dropped|role ".*" already exists'; then
    die "la carga de la base tuvo errores; ver $log"
  fi
}

restore_app() {
  local app="$1" src="${2%/}" stack volumes prev vol old target rel answer upload media
  stack="$STACK_ROOT/$app"
  case "$app" in
    n8n | jellyfin | immich | paperless | odoo | nextcloud | signage | frigate) ;;
    *) die "app desconocida: $app" ;;
  esac
  [[ -f "$src$stack/docker-compose.yml" ]] || die "el backup en $src no contiene $app."
  volumes="$(docker info -f '{{.DockerRootDir}}')/volumes"
  [[ -d "$volumes" ]] || die "Docker no responde."
  local dumps="$src$WORK"
  case "$app" in
    odoo | nextcloud) check_dump "$dumps/$app.sql" 'PostgreSQL database cluster dump complete' ;;
    immich) check_dump "$dumps/immich.sql" 'PostgreSQL database dump complete' ;;
    signage) check_dump "$dumps/signage.sql" 'Dump completed' ;;
  esac

  prev="/var/backups/minipc-previo/$app-$(date +%Y%m%d-%H%M%S)"
  echo "Voy a reemplazar $app por la copia de $src."
  echo "Los datos actuales se guardan en $prev."
  read -r -p "Escribi '$app' para confirmar: " answer
  [[ "$answer" == "$app" ]] || die "cancelado, no se cambio nada."
  mkdir -p "$prev/volumes"

  # 1. Apagar y apartar lo actual (se mueve, no se borra).
  if [[ -f "$stack/docker-compose.yml" ]]; then
    (cd "$stack" && docker compose down)
  fi
  if [[ -d "$stack" ]]; then mv "$stack" "$prev/stack"; fi
  mkdir -p "$STACK_ROOT"
  cp -a "$src$stack" "$stack"
  # La GPU puede no existir en el equipo nuevo.
  if [[ ! -d /dev/dri ]]; then rm -f "$stack/docker-compose.override.yml"; fi
  case "$app" in
    paperless)
      media="$(sed -n 's|^ *- "\(.*\):/usr/src/paperless/consume".*|\1|p' "$stack/docker-compose.yml")"
      if [[ -n "$media" ]]; then install -d -m 775 -o 1000 -g 1000 "$media"; fi
      ;;
    immich)
      upload="$(sed -n 's/^UPLOAD_LOCATION=//p' "$stack/.env")"
      mkdir -p "$upload"
      # Agrega lo que falte; no borra ni pisa fotos existentes.
      if [[ -d "$src$upload" ]]; then rsync -a --ignore-existing "$src$upload/" "$upload/"; fi
      ;;
  esac

  # 2. Crear contenedores y volumenes sin iniciarlos, y copiar los datos.
  (cd "$stack" && docker compose create)
  while IFS= read -r vol; do
    [[ -n "$vol" ]] || continue
    if [[ -d "$volumes/$vol/_data" ]]; then mv "$volumes/$vol/_data" "$prev/volumes/$vol"; fi
    if [[ -d "$src$volumes/$vol/_data" ]]; then
      cp -a "$src$volumes/$vol/_data" "$volumes/$vol/_data"
    else
      # Bases y caches: vacios, con el mismo dueno que tenian.
      install -d -m 755 "$volumes/$vol/_data"
      chown --reference="$prev/volumes/$vol" "$volumes/$vol/_data"
    fi
  done < <(docker volume ls -q --filter "label=com.docker.compose.project=$app")
  # Nunca dar por bueno un volumen del backup que no se haya copiado.
  for old in "$src$volumes/${app}_"*/_data; do
    [[ -d "$old" ]] || continue
    vol="$(basename "$(dirname "$old")")"
    [[ -d "$prev/volumes/$vol" && -d "$volumes/$vol/_data" ]] ||
      die "el volumen $vol no se restauro. Los datos anteriores estan en $prev."
  done

  # 3. Bases de datos.
  if [[ -d "$dumps/sqlite" ]]; then
    while IFS= read -r -d '' old; do
      rel="${old#"$dumps/sqlite"}"
      case "$rel" in
        "$volumes/${app}_"* | "$stack/"*) ;;
        *) continue ;;
      esac
      target="$rel"
      if [[ -e "$target" ]]; then
        chown --reference="$target" "$old"
        chmod --reference="$target" "$old"
      else
        chown --reference="$(dirname "$target")" "$old"
      fi
      rm -f "$target" "$target-wal" "$target-shm" "$target-journal"
      cp -a "$old" "$target"
    done < <(find "$dumps/sqlite" -type f -print0)
  fi
  case "$app" in
    odoo | nextcloud)
      (cd "$stack" && docker compose up -d db)
      load_postgres "${app}_db" "$app" "$dumps/$app.sql" "$prev/carga.log"
      ;;
    immich)
      (cd "$stack" && docker compose up -d database)
      wait_for docker exec immich_postgres pg_isready -h 127.0.0.1 -U postgres -d immich || die "immich_postgres no arranca."
      # Ajuste de search_path indicado por la documentacion de Immich.
      sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
        "$dumps/immich.sql" |
        docker exec -i immich_postgres psql -q -U postgres -d immich --single-transaction --set ON_ERROR_STOP=on \
          > "$prev/carga.log" 2>&1 || die "fallo la carga; ver $prev/carga.log"
      ;;
    signage)
      (cd "$stack" && docker compose up -d cms-db)
      # shellcheck disable=SC2016
      wait_for docker exec signage_db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -h127.0.0.1 -ucms -e "select 1" cms' ||
        die "signage_db no arranca."
      # shellcheck disable=SC2016
      docker exec -i signage_db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" exec mysql -ucms cms' \
        < "$dumps/signage.sql" > "$prev/carga.log" 2>&1 || die "fallo la carga; ver $prev/carga.log"
      ;;
  esac

  # 4. Iniciar todo.
  (cd "$stack" && docker compose up -d)
  echo "$app restaurado. Verifica que funcione antes de borrar $prev."
}

case "${1:-}" in
  run)
    exec 9> /run/lock/minipc-backup.lock
    flock -n 9 || { echo "Ya hay un backup en curso."; exit 1; }
    if run_backup; then
      ping_health ""
      echo "Backup completo."
    else
      ping_health "/fail"
      echo "Backup con errores." >&2
      exit 1
    fi
    ;;
  list | check)
    cmd="$1"
    [[ "$cmd" == list ]] && cmd=snapshots
    for file in "$ETC"/dest.d/*.env; do
      echo "== $(basename "$file" .env)"
      with_dest "$file" "$cmd"
    done
    ;;
  open) with_dest "$2" cat config >/dev/null ;;
  init) with_dest "$2" cat config >/dev/null 2>&1 || with_dest "$2" init ;;
  restore)
    [[ $# -eq 3 || $# -eq 4 ]] || { echo "Uso: minipc-backup restore <usb|nube> <carpeta> [snapshot]"; exit 1; }
    mkdir -p "$3"
    [[ -z "$(ls -A "$3")" ]] || { echo "ERROR: $3 no esta vacia." >&2; exit 1; }
    with_dest "$ETC/dest.d/$2.env" restore "${4:-latest}" --tag minipc --target "$3"
    echo "Archivos en $3. No se modifico nada en produccion."
    ;;
  restore-app)
    [[ $# -eq 3 ]] || { echo "Uso: minipc-backup restore-app <app> <carpeta>"; exit 1; }
    exec 9> /run/lock/minipc-backup.lock
    flock -n 9 || die "hay un backup en curso; espera a que termine."
    restore_app "$2" "$3"
    ;;
  *) sed -n '2s/^# //p' "$0"; exit 1 ;;
esac
EOF
  chmod 755 "$BACKUP_BIN"
}

# Prueba el destino antes de guardarlo.
save_dest() {
  local tmp="$1" name="$2"
  local action=init
  # Al recuperar solo se abre un repositorio existente; nunca se crea otro.
  if [[ "$RECOVERY" == 1 ]]; then action=open; fi
  if "$BACKUP_BIN" "$action" "$tmp"; then
    mv "$tmp" "$BACKUP_ETC/dest.d/$name.env"
    echo "Destino '$name' listo."
  else
    rm -f "$tmp"
    echo "ERROR: no se pudo usar el destino '$name'; no quedo configurado." >&2
    return 1
  fi
}

add_usb_dest() {
  local part uuid fstype mount=/mnt/minipc-backup tmp
  echo "Particiones disponibles (el disco NO se formatea):"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,TRAN,MOUNTPOINTS
  part="$(prompt_default "Particion del disco USB (ej. /dev/sdb1)" "")"
  if [[ ! -b "$part" ]]; then echo "ERROR: '$part' no es una particion." >&2; return 1; fi
  uuid="$(blkid -s UUID -o value "$part" || true)"
  fstype="$(blkid -s TYPE -o value "$part" || true)"
  if [[ -z "$uuid" || -z "$fstype" ]]; then
    echo "ERROR: $part no tiene formato. Formatealo antes (ej. ext4)." >&2
    return 1
  fi
  if grep -qE '^(/|/boot.*|/home|/var|\[SWAP\])$' <<< "$(lsblk -nro MOUNTPOINTS "$part")"; then
    echo "ERROR: $part es parte del sistema." >&2
    return 1
  fi

  mkdir -p "$mount"
  if mountpoint -q "$mount"; then umount "$mount"; fi
  sed -i "\|[[:space:]]${mount}[[:space:]]|d" /etc/fstab
  echo "UUID=$uuid $mount $fstype defaults,noatime,nofail,x-systemd.device-timeout=10s 0 0" >> /etc/fstab
  systemctl daemon-reload
  mount "$mount" || return 1

  tmp="$(mktemp)"
  printf 'USB_MOUNT=%q\nRESTIC_REPOSITORY=%q\n' "$mount" "$mount/$(hostname)" > "$tmp"
  save_dest "$tmp" usb
}

add_cloud_dest() {
  local endpoint bucket region key secret tmp
  echo "Sirve cualquier servicio compatible con S3 (Backblaze B2, Cloudflare R2, Wasabi, AWS)."
  endpoint="$(prompt_default "Endpoint S3 (ej. s3.us-west-004.backblazeb2.com)" "")"
  bucket="$(prompt_default "Bucket (ya creado)" "")"
  region="$(prompt_default "Region (vacio si no aplica)" "")"
  key="$(prompt_default "Access Key ID" "")"
  read -r -s -p "Secret Access Key: " secret
  echo ""
  if [[ -z "$endpoint" || -z "$bucket" || -z "$key" || -z "$secret" ]]; then
    echo "ERROR: faltan datos del servicio en la nube." >&2
    return 1
  fi
  endpoint="${endpoint#https://}"
  tmp="$(mktemp)"
  {
    printf 'RESTIC_REPOSITORY=%q\n' "s3:https://${endpoint%/}/$bucket/$(hostname)"
    printf 'AWS_ACCESS_KEY_ID=%q\nAWS_SECRET_ACCESS_KEY=%q\n' "$key" "$secret"
    if [[ -n "$region" ]]; then printf 'AWS_DEFAULT_REGION=%q\n' "$region"; fi
  } > "$tmp"
  save_dest "$tmp" nube
}

install_backup_units() {
  cat > /etc/systemd/system/minipc-backup.service <<EOF
[Unit]
Description=Backup de stacks del MiniPC
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=STACK_ROOT=${STACK_ROOT}
ExecStart=${BACKUP_BIN} run
Nice=10
IOSchedulingClass=idle
EOF
  cat > /etc/systemd/system/minipc-backup.timer <<'EOF'
[Unit]
Description=Backup diario del MiniPC

[Timer]
OnCalendar=*-*-* 03:00:00
RandomizedDelaySec=45m
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 /etc/systemd/system/minipc-backup.{service,timer}
  systemctl daemon-reload
}

# Equipo nuevo: conecta un backup existente SIN crear copias nuevas. Una copia
# del equipo vacio pasaria a ser la mas reciente.
setup_recovery() {
  local choice pass
  if [[ -f "$BACKUP_ETC/password" ]]; then
    echo "ERROR: este equipo ya tiene backups configurados. Usa 'minipc-backup list'." >&2
    return 1
  fi
  echo "El backup se guarda por hostname. Este equipo se llama: $(hostname)"
  if ! prompt_yn "Es el mismo nombre que tenia el equipo original?" "N"; then
    echo "Cambialo con 'hostnamectl set-hostname NOMBRE' y volve a ejecutar."
    return 1
  fi
  read -r -s -p "Clave del backup (la que guardaste fuera del equipo): " pass
  echo ""
  [[ -n "$pass" ]] || { echo "ERROR: la clave es obligatoria." >&2; return 1; }
  choice="$(prompt_default "Origen: 1) USB  2) Nube" "1")"

  install -d -m 700 "$BACKUP_ETC"
  printf '%s\n' "$pass" > "$BACKUP_ETC/password"
  install_backup_tool
  RECOVERY=1
  if [[ "$choice" == 2 ]]; then add_cloud_dest; else add_usb_dest; fi || {
    rm -f "$BACKUP_ETC/password"
    return 1
  }
  install_backup_units
  "$BACKUP_BIN" list
  echo "Backup conectado. Los backups automaticos quedan APAGADOS hasta que los actives:"
  echo "  systemctl enable --now minipc-backup.timer"
}

setup_backup() {
  local choice url rc=0
  echo ""
  echo "Backups automaticos (diarios, cifrados):"
  echo "  1) Disco USB   2) Nube (S3)   3) Ambos   0) Omitir / no cambiar"
  choice="$(prompt_default "Destino" "0")"
  case "$choice" in
    1 | 2 | 3) ;;
    *) return 0 ;;
  esac

  install_backup_tool
  if [[ "$choice" != 2 ]]; then add_usb_dest || rc=1; fi
  if [[ "$choice" != 1 ]]; then add_cloud_dest || rc=1; fi
  if ! compgen -G "$BACKUP_ETC/dest.d/*.env" >/dev/null; then
    echo "ERROR: los backups NO quedaron configurados." >&2
    return 1
  fi

  url="$(prompt_default "URL de monitoreo tipo healthchecks.io (vacio para omitir)" "")"
  if [[ -n "$url" ]]; then printf 'HEALTHCHECK_URL=%q\n' "$url" > "$BACKUP_ETC/alert.env"; fi

  install_backup_units
  systemctl enable --now minipc-backup.timer
  systemctl start --no-block minipc-backup.service
  echo "Primer backup en curso: journalctl -fu minipc-backup"
  echo "IMPORTANTE: guarda FUERA de este equipo la clave de $BACKUP_ETC/password."
  echo "Sin esa clave los backups no se pueden recuperar."
  return "$rc"
}

# ------------------------------------------------------------------------------
# 8. Menu interactivo
# ------------------------------------------------------------------------------
show_url() {
  local name="$1" scheme="$2" port="$3" ts="${TS_NAME:-$TS_IP}"
  echo "  $name"
  if [[ -n "$LAN_IP" ]]; then echo "    LAN:       $scheme://$LAN_IP:$port"; fi
  if [[ -n "$ts" ]]; then echo "    Tailscale: $scheme://$ts:$port"; fi
}

main_menu() {
  base_system_setup
  install_docker
  install_container_firewall
  setup_tailscale
  install_casaos
  detect_addresses
  deploy_admin_stack

  cat <<'EOF'

Selecciona perfiles a desplegar (separados por espacio, ej. '1 6', o '0' para ninguno):
  [Personal / Homelab]
    1) n8n (automatizaciones / webhooks)
    2) Jellyfin (multimedia)
    3) Immich (fotos/videos con IA)
    4) Paperless-ngx (OCR y documentos)
  [Negocios / B2B]
    5) Odoo (ERP / POS / gestion local)
    6) Nextcloud (nube privada de oficina)
    7) Carteleria digital (Xibo CMS)
    8) Frigate NVR (camaras IP)
    0) Ninguno
  (VoIP: conviene FreePBX en una VM dedicada, no en este stack.)
EOF

  local -a choices=() ok=() failed=()
  local opt entry profile rc
  read -r -a choices -p "Opciones: "

  for opt in "${choices[@]}"; do
    case "$opt" in
      1) entry="n8n http 5678" ;;
      2) entry="jellyfin http 8096" ;;
      3) entry="immich http 2283" ;;
      4) entry="paperless http 8000" ;;
      5) entry="odoo http 8069" ;;
      6) entry="nextcloud http 8080" ;;
      7) entry="signage http 8082" ;;
      8) entry="frigate https 8971" ;;
      0) continue ;;
      *) echo "Opcion no valida: $opt"; continue ;;
    esac
    profile="${entry%% *}"
    # Subshell fuera de un "if", para que set -e siga activo adentro y un
    # perfil con error no frene a los demas.
    set +e
    (set -e; deploy_profile "$profile")
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then ok+=("$entry"); else failed+=("$profile"); fi
  done

  if [[ " ${ok[*]} " == *" n8n http "* ]] &&
    prompt_yn "Recibir webhooks de n8n desde internet (Tailscale Funnel)?" "N"; then
    setup_n8n_webhooks || failed+=("webhooks")
  fi
  setup_backup || failed+=("backup")

  echo ""
  echo "==> Resumen"
  local name scheme port
  for entry in "${ok[@]}"; do
    read -r name scheme port <<< "$entry"
    show_url "$name" "$scheme" "$port"
  done
  if [[ -n "$TS_IP" ]]; then echo "  dozzle (solo Tailscale): http://${TS_NAME:-$TS_IP}:8888"; fi
  if [[ "${#ok[@]}" -gt 0 ]]; then
    echo "Crea ya los usuarios admin: en varias apps, el primero que entra queda como administrador."
  fi
  echo "Log: $LOG_FILE | Stacks y credenciales: $STACK_ROOT"
  if [[ "${#failed[@]}" -gt 0 ]]; then
    echo "FALLARON: ${failed[*]}"
    exit 1
  fi
}

case "${1:-todo}" in
  todo) main_menu ;;
  backup) umask 077; setup_backup ;;
  recuperar) umask 077; setup_recovery ;;
  webhooks) umask 077; detect_addresses; setup_n8n_webhooks ;;
  *) echo "Uso: $0 [backup|recuperar|webhooks]" >&2; exit 1 ;;
esac
