![ScreenShot](logo.png)

# Setup Matrix with docker-compose

This repository helps you run your messaging application.

You can set up all you need for the matrix in less than an hour. It will install the following applications for you.

- Synapse
- Element
- PostgreSQL
- LiveKit SFU (media server for calls)
- lk-jwt-service (MatrixRTC authorization service)
- Nginx
- Traefik

Calls use MatrixRTC with Element Call and LiveKit. Coturn is not used and not needed.

# Requirements

- Docker
- Docker-compose
- Synapse 1.167 or newer, and lk-jwt-service 0.11 or newer (see `.env.example`)

# Setup DNS records
You need to have a domain; and you need to add four subdomains (A record) to it.

```
example.com
matrix.example.com
web.example.com
rtc.example.com
```

- Every record must point to your server IP.
- `rtc.example.com` must always be **DNS only**. It serves LiveKit, and a CDN cannot proxy its media ports. Never put `rtc.example.com` behind a CDN.
- `example.com`, `matrix.example.com` and `web.example.com` can be **DNS only**, or behind a CDN like Cloudflare. See [Setup with a CDN](#setup-with-a-cdn).

LiveKit is served on `rtc.example.com`. No extra path is needed.

lk-jwt-service has no public URL. Only Synapse talks to it on the internal Docker network.

# Setup with a CDN

You can put `example.com`, `matrix.example.com` and `web.example.com` behind Cloudflare (or another CDN), as long as the DNS records work as below.

| Record | Proxy | Why |
| --- | --- | --- |
| `example.com` | On | Only HTTP: well-known files |
| `web.example.com` | On | Only HTTP: Element Web |
| `matrix.example.com` | On | HTTP and WebSocket only |
| `rtc.example.com` | **Off (DNS only)** | LiveKit uses TCP 7881 and UDP 50100-50200. A CDN does not proxy these ports. |

If the whole stack was installed without a CDN, you can turn the proxy on later for these three records. No change is needed in the compose file or in `homeserver.yaml`.

## Cloudflare steps

1. In **DNS > Records**, set `rtc` to **DNS only** (grey cloud). Set `example.com`, `matrix` and `web` to **Proxied** (orange cloud).
2. In **SSL/TLS > Overview**, set the mode to **Full (strict)**. This lets Traefik get and use its Let's Encrypt certificate.
3. In **Security > Bots**, turn **Bot Fight Mode** off. It can block Matrix federation and server-to-server requests.
4. In **Security > WAF**, make sure no rule blocks or challenges `/_matrix/` paths. Federation servers do not run JavaScript and cannot pass a challenge.
5. Keep port 80 open on the server. Let's Encrypt uses the HTTP challenge, and Cloudflare passes it to Traefik.
6. Keep the firewall ports open on the `rtc` server side too: TCP 7881 and UDP 50100-50200.

## Limits and risks

- **Federation**: Synapse is reached through Cloudflare. Some homeservers or Cloudflare rules can block federation requests. If federation fails, test with the `matrix` record set to DNS only.
- **Uploads**: the Cloudflare free plan limits request bodies to 100 MB. Large file uploads to Matrix fail above this limit. The limit is per plan; check your plan.
- **Client IP**: Synapse sees the Cloudflare IP, not the real user IP. Rate limits and logs are less accurate.
- **Calls**: call signalling goes through `matrix.example.com` over WebSocket, which Cloudflare supports. Media goes directly to `rtc.example.com`.
- **Let's Encrypt**: if the certificate request fails after you turn on the proxy, set the three records back to DNS only for a few minutes, then turn the proxy on again.

# Open firewall ports
LiveKit sends media over UDP and TCP. Traefik cannot proxy this traffic.

```
TCP 80, 443   web, Synapse, call signalling
TCP 7881      LiveKit media fallback over TCP
UDP 50100-50200   LiveKit media
```

# Automatic Installation
You can simply setup the matrix with all dependencies using below command: (We recommend using Ubuntu server for high compatibility)
```shell
sudo bash setup.sh <your-domain.com> <your-server-ip>
```

The script asks for the PostgreSQL password on the terminal. It is not passed as a command-line argument, so it does not show in `ps` or shell history.

Well done! Read the [Testing](#testing) section :)

# Manual Installation
If you like to do all the actions by yourself follow these steps:

---

1. Clone the repository and go to the `matrix` directory

---

2. Copy `.env.example` to `.env` and change `DOMAIN` in `.env` file to your domain

---

3. Generate the call backend secrets and config files

Secrets and the call backend config live in `data/matrix-rtc/`, next to the `matrix/` directory. A Docker volume named `rtc_data` points to it with a relative path (`../data/matrix-rtc`). No absolute path is needed in `.env`. The directory is ignored by git.

```shell
mkdir -p ../data/matrix-rtc/secrets
chmod 700 ../data/matrix-rtc ../data/matrix-rtc/secrets
LIVEKIT_SECRET=$(openssl rand -hex 32)
AS_TOKEN=$(openssl rand -hex 32)
HS_TOKEN=$(openssl rand -hex 32)
printf '%s' "$LIVEKIT_SECRET" > ../data/matrix-rtc/secrets/livekit_secret
chmod 600 ../data/matrix-rtc/secrets/livekit_secret
```

All Docker volumes in the compose file point to local directories with relative paths: `../data/matrix-rtc` for call secrets and config, and `../data/...` for Traefik certificates, Nginx config, Synapse data, the PostgreSQL data and Element Web config. Compose resolves these paths from the `matrix/` directory. Create the subdirectories of `data/` once:

```shell
mkdir -p ../data/traefik_certs ../data/nginx_conf ../data/synapse_data ../data/synapse_db_data ../data/element
```

Create `data/matrix-rtc/secrets/lk-jwt-service-registration.yaml` (keep both tokens for Synapse and lk-jwt-service):

```yaml
id: lk-jwt-service
as_token: "<AS_TOKEN>"
hs_token: "<HS_TOKEN>"
sender_localpart: _lk_jwt_service
namespaces:
  users:
    - exclusive: false
      regex: ".*"
url: null
io.element.msc4502.scopes: ["urn:matrix:client:io.element.msc4502:rooms:is_joined"]
io.element.msc4512.proxy_prefix: "rtc/livekit"
io.element.msc4512.proxy_url: "http://lk-jwt-service:8080"
```

Create `data/matrix-rtc/livekit.yaml` with the same secret:

```yaml
port: 7880
rtc:
  tcp_port: 7881
  port_range_start: 50100
  port_range_end: 50200
  use_external_ip: true
keys:
  lk-jwt-service: "<LIVEKIT_SECRET>"
room:
  auto_create: false
webhook:
  api_key: lk-jwt-service
  urls:
    - http://lk-jwt-service:8080/sfu_webhook
```

---

4. Run `docker-compose up` and after 1 minute stop it to do the next action.

---

5. Edit the `../data/nginx_conf/default.conf` and add these lines in the bottom
   of the file before `}`, then change the `example.com` to your domain.

```
    location /.well-known/matrix/server {
        access_log off;
        add_header Access-Control-Allow-Origin *;
        default_type application/json;
        return 200 '{"m.server": "matrix.example.com:443"}';
    }

    location /.well-known/matrix/client {
        access_log off;
        add_header Access-Control-Allow-Origin *;
        default_type application/json;
        return 200 '{"m.homeserver": {"base_url": "https://matrix.example.com"}}';
    }
```

---

6. Change the `example.com` with your domain in the below command and run it
```
docker run -it --rm -v "$(pwd)/../data/synapse_data:/data" -e SYNAPSE_SERVER_NAME=example.com -e SYNAPSE_REPORT_STATS=yes matrixdotorg/synapse:v1.167.1 generate
```

---

7. Edit `../data/synapse_data/homeserver.yaml` file and change it as below:

- You need to replace the database config with PostgreSQL

Don't worry about the database security, this is not going to be exposed to the internet.

```yaml
database:
  name: psycopg2
  txn_limit: 10000
  args:
    user: synapse
    password: aComplexPassphraseNobodyCanGuess
    database: synapse
    host: synapse_db
    port: 5432
    cp_min: 5
    cp_max: 10
```

- Add below configuration to the end of the file
- Change all `example.com` to your domain address.
- The registration file must be reachable in the container at `/data/rtc/secrets/lk-jwt-service-registration.yaml`. The `rtc_data` volume mounts the local `data/matrix-rtc/` directory at `/data/rtc` inside Synapse.

```yaml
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
      url: wss://rtc.example.com
  advertise_msc4195_stable: true
```

`m.livekit` is the stable transport. The deprecated `livekit` transport and the public `/livekit/jwt` path are not used.

---

8. By default, registration is disabled, and users must be added using the command line. If you want to allow
everybody to register in your matrix, you can add the below line to the end of `../data/synapse_data/homeserver.yaml` file.

```
enable_registration: true
enable_registration_without_verification: true
```

If you need to have email verification enabled or a captcha on registration, you can read the link below:

https://element-hq.github.io/synapse/latest/usage/configuration/config_documentation.html#registration

---

9. Configure the Element to use your homeserver address by default, and make Element Call the only call method.

Element uses matrix.org as default homeserver, if you are not able to access matrix.org , the element shows white screen and it loads after 60 seconds.

Edit `../data/element/config.json` and change the url at `line 4` to your domain
```
"base_url": "https://matrix.example.com"
```

And add this top-level option to the same file:
```json
"element_call": {
  "use_exclusively": true
}
```

---

10. Run the containers with `docker-compose up` and if everything goes well, stop them
   and run the `docker-compose up -d` to run these containers in the background.

---

11. Add new user

Run the below command to create a user.

```
docker exec -it matrix_synapse_1 register_new_matrix_user -c /data/homeserver.yaml http://localhost:8008
```

# Testing

1. The matrix URL (`https://matrix.example.com`) must show the synapse default page
2. Nginx must respond to these two URLs
    - https://example.com/.well-known/matrix/client
    - https://example.com/.well-known/matrix/server
3. You can test the federation on the link below
    - https://federationtester.matrix.org/
4. You can log in to your Element client at `https://web.example.com`
5. Start a call between two users. Check that both users see and hear each other.
6. Check that `https://rtc.example.com` answers (LiveKit needs HTTPS for the WebSocket URL).
7. Check that `lk-jwt-service` is healthy and has no public route:
    - `docker compose -f matrix/docker-compose.yml ps` shows `lk-jwt-service` as `healthy`
    - `https://matrix.example.com/livekit/jwt/healthz` returns `404`

## For more information, you can read the official docs:

- Synapse MatrixRTC config: https://element-hq.github.io/synapse/latest/usage/configuration/config_documentation.html#matrix_rtc
- lk-jwt-service deployment: https://github.com/element-hq/lk-jwt-service/blob/main/docs/deployment.md
- Element Call self hosting: https://github.com/element-hq/element-call/blob/main/docs/self_hosting.md
- Element Web config: https://web-docs.element.dev/config.html

## Stop services
It's just stop containers
```shell
docker-compose -f matrix/docker-compose.yml down
```

You can run services again with
```shell
docker-compose -f matrix/docker-compose.yml up -d
```

## Stop services with DELETE all matrix data
It removes the docker containers and volumes. Because all volumes point to the local `data/` folder, delete that folder too to remove all data:
```shell
docker-compose -f matrix/docker-compose.yml down -v
rm -rf data
```
