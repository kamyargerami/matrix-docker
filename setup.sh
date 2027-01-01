#!/bin/bash

# --- Color Definitions ---
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

DOMAIN=$1

# Usage: sudo ./setup.sh <domain>
if [ -z "$DOMAIN" ]; then
    echo -e "${RED}Error: Missing parameters.${NC}"
    echo "Usage: sudo $0 <your-domain.com>"
    exit 1
fi

# Read the PostgreSQL password from the terminal so it does not appear in `ps` or shell history.
if [ -t 0 ]; then
    read -rsp "Choose your PostgreSQL password: " PG_PASS
    echo
else
    read -r PG_PASS
fi
if [ -z "$PG_PASS" ]; then
    echo -e "${RED}Error: Empty PostgreSQL password.${NC}"
    exit 1
fi

# Pick docker compose (v2 plugin) when available, else the old docker-compose binary.
if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE="docker-compose"
else
    echo -e "${RED}Error: Neither 'docker compose' nor 'docker-compose' was found.${NC}"
    exit 1
fi

echo -e "${CYAN}🚀 Starting Matrix Deployment for $DOMAIN...${NC}"

cd matrix || exit
cp .env.example .env
chmod 600 .env
source .env

# --- Local data paths (everything lives next to matrix/) ---
umask 077
ROOT_DIR="$(cd .. && pwd)"
DATA_DIR="$ROOT_DIR/data"
RTC_DIR="$DATA_DIR/matrix-rtc"
SECRETS_DIR="$RTC_DIR/secrets"
LIVEKIT_CONF="$RTC_DIR/livekit.yaml"
SYNAPSE_CONF="$DATA_DIR/synapse_data/homeserver.yaml"
NGINX_CONF="$DATA_DIR/nginx_conf/default.conf"
ELEMENT_CONF="$DATA_DIR/element/config.json"

# 1. Write params to .env file
echo -e "${GREEN}--- Configuring .env file ---${NC}"
sed -i "s|DOMAIN=example.com|DOMAIN=$DOMAIN|g" .env
PG_PASS_ESC=$(printf '%s' "$PG_PASS" | sed 's/[|&\\]/\\&/g')
sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$PG_PASS_ESC|" .env
source .env

# 2. Prevent Reinstall
if [ -f "$SYNAPSE_CONF" ]; then
    echo -e "${RED}🛑 Error: An existing installation was detected at $SYNAPSE_CONF${NC}"
    echo -e "${YELLOW}To reinstall, please remove the docker volumes first: $COMPOSE -f matrix/docker-compose.yml down -v ; rm matrix/data/* -R ${NC}"
    exit 1
fi

# 3. Generate secrets and call backend configs (before the first start)
echo -e "${GREEN}--- Generating Secure Keys ---${NC}"
mkdir -p "$SECRETS_DIR" \
    "$DATA_DIR/traefik_certs" \
    "$DATA_DIR/nginx_conf" \
    "$DATA_DIR/synapse_data" \
    "$DATA_DIR/synapse_db_data" \
    "$DATA_DIR/element"

LIVEKIT_SECRET=$(openssl rand -hex 32)
AS_TOKEN=$(openssl rand -hex 32)
HS_TOKEN=$(openssl rand -hex 32)

# Secrets are owner-only (root). Both containers run as root and can still read them.
chmod 700 "$SECRETS_DIR"
printf '%s' "$LIVEKIT_SECRET" > "$SECRETS_DIR/livekit_secret"
chmod 600 "$SECRETS_DIR/livekit_secret"

cat <<EOF > "$SECRETS_DIR/lk-jwt-service-registration.yaml"
id: lk-jwt-service
as_token: "$AS_TOKEN"
hs_token: "$HS_TOKEN"
sender_localpart: _lk_jwt_service
namespaces:
  users:
    - exclusive: false
      regex: ".*"
url: null
io.element.msc4502.scopes: ["urn:matrix:client:io.element.msc4502:rooms:is_joined"]
io.element.msc4512.proxy_prefix: "rtc/livekit"
io.element.msc4512.proxy_url: "http://lk-jwt-service:8080"
EOF

cat <<EOF > "$LIVEKIT_CONF"
port: 7880
rtc:
  tcp_port: 7881
  port_range_start: 50100
  port_range_end: 50200
  use_external_ip: true
keys:
  lk-jwt-service: $LIVEKIT_SECRET
room:
  auto_create: false
webhook:
  api_key: lk-jwt-service
  urls:
    - http://lk-jwt-service:8080/sfu_webhook
EOF

# 4. Generate Initial Synapse Config (Defaults to SQLite)
echo -e "${YELLOW}--- Generating initial Synapse configuration ---${NC}"
docker run --rm \
    -v "$DATA_DIR/synapse_data:/data" \
    -e SYNAPSE_SERVER_NAME=$DOMAIN \
    -e SYNAPSE_REPORT_STATS=yes \
    matrixdotorg/synapse:$SYNAPSE_VERSION generate

# 5. Initial Run to initialize volumes/configs
echo -e "${YELLOW}--- Initializing docker volumes ---${NC}"
$COMPOSE up -d
echo -e "${YELLOW}--- Wait 20 seconds ---${NC}"
sleep 20
$COMPOSE stop

# 6. Patch Nginx Configuration
echo -e "${GREEN}--- Patching Nginx config ---${NC}"
sed -i '/^}/i \
\
    location /.well-known/matrix/server {\
        access_log off;\
        add_header Access-Control-Allow-Origin *;\
        default_type application/json;\
        return 200 '\''{"m.server": "matrix.example.com:443"}'\'';\
    }\
\
    location /.well-known/matrix/client {\
        access_log off;\
        add_header Access-Control-Allow-Origin *;\
        default_type application/json;\
        return 200 '\''{"m.homeserver": {"base_url": "https://matrix.example.com"}}'\'';\
    }\
' $NGINX_CONF
sudo sed -i "s|example.com|$DOMAIN|g" $NGINX_CONF

# 7. Patch Synapse Configuration (SQLite -> Postgres + MatrixRTC + app service)
echo -e "${GREEN}--- Switching Synapse to Postgres & enabling MatrixRTC ---${NC}"

# Remove the default SQLite database block (from 'database:' until the next top-level key)
sudo sed -i '/database:/,/^[^ ]/ { /^database:/d; /^  /d; }' $SYNAPSE_CONF

sudo bash -c "cat <<EOF >> $SYNAPSE_CONF

database:
  name: psycopg2
  txn_limit: 10000
  args:
    user: synapse
    password: $PG_PASS
    database: synapse
    host: synapse_db
    port: 5432
    cp_min: 5
    cp_max: 10

app_service_config_files:
  - /data/rtc/secrets/lk-jwt-service-registration.yaml

experimental_features:
  msc3266_enabled: true
  msc4143_enabled: true
  msc4222_enabled: true
  msc4502_enabled: true
  msc4512_enabled: true

max_event_delay_duration: 24h

rc_message:
  per_second: 0.5
  burst_count: 30

rc_delayed_event_mgmt:
  per_second: 1
  burst_count: 20

matrix_rtc:
  transports:
    - type: m.livekit
      url: wss://rtc.$DOMAIN
  advertise_msc4195_stable: true

enable_registration: true
enable_registration_without_verification: true
EOF"

# 8. Patch Element Configuration
echo -e "${GREEN}--- Patching Element Web config ---${NC}"
sudo sed -i "s|https://matrix-client.matrix.org|https://matrix.$DOMAIN|g" $ELEMENT_CONF
sudo sed -i "s|\"server_name\": \"matrix.org\"|\"server_name\": \"$DOMAIN\"|g" $ELEMENT_CONF
sudo sed -i '1a\  "element_call": {\n    "use_exclusively": true\n  },' $ELEMENT_CONF

# 9. Final Start
echo -e "${CYAN}--- Finalizing Deployment ---${NC}"
$COMPOSE up -d

echo -e "\n-------------------------------------------------------"
echo -e "${GREEN}✅ Deployment Complete!${NC}"
echo -e "Main Domain:   ${YELLOW}$DOMAIN${NC}"
echo -e "Element Web:   ${CYAN}https://web.$DOMAIN${NC}"
echo -e "Homeserver:    ${CYAN}https://matrix.$DOMAIN${NC}"
echo -e "Calls/SFU:     ${CYAN}wss://rtc.$DOMAIN${NC}"
echo -e "Logs:          ${YELLOW}$COMPOSE -f matrix/docker-compose.yml logs -f${NC}"
echo -e "Add admin (wait a minute before run it):  ${YELLOW}docker exec -it matrix_synapse_1 register_new_matrix_user -c /data/homeserver.yaml http://localhost:8008${NC}"
echo -e "${YELLOW}Open UDP 50100-50200 and TCP 7881 on your firewall for calls.${NC}"
echo -e "-------------------------------------------------------\n"
