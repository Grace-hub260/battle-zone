#!/usr/bin/env bash
# Sets up the Collecto relay on a fresh Ubuntu server. Run as root:  bash setup.sh
set -e
if [ "$(id -u)" != "0" ]; then echo "Run as root"; exit 1; fi
DOMAIN="relay.diamondtraders.co"
read -r -p "Collecto username [diamondtraders]: " CU; CU=${CU:-diamondtraders}
read -r -s -p "Collecto API key (hidden while typing): " CK; echo
read -r -s -p "Relay token (the long secret I gave you): " RT; echo
[ -n "$CK" ] && [ -n "$RT" ] || { echo "API key and token are required"; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl ca-certificates debian-keyring debian-archive-keyring apt-transport-https gnupg ufw
if ! command -v node >/dev/null || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 18 ]; then
  apt-get install -y nodejs
fi
if ! command -v node >/dev/null || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 18 ]; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi
if ! command -v caddy >/dev/null; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -y && apt-get install -y caddy
fi

mkdir -p /opt/collecto-relay
cat > /opt/collecto-relay/relay.js <<'RELAYJS'
// Collecto relay: forwards a few Collecto calls from a server with a fixed IP.
// Needs Node 18+. No packages. Environment: COLLECTO_USERNAME, COLLECTO_API_KEY, RELAY_TOKEN, optional PORT.
const http = require("http");
const crypto = require("crypto");
const { COLLECTO_USERNAME, COLLECTO_API_KEY, RELAY_TOKEN } = process.env;
const PORT = Number(process.env.PORT || 8080);
if (!COLLECTO_USERNAME || !COLLECTO_API_KEY || !RELAY_TOKEN) { console.error("Missing environment variables"); process.exit(1); }
const ALLOWED = new Set(["requestToPay", "requestToPayStatus", "initiatePayout", "payoutStatus", "currentBalance"]);
const same = (a, b) => { const x = Buffer.from(String(a)), y = Buffer.from(String(b)); return x.length === y.length && crypto.timingSafeEqual(x, y); };

http.createServer((req, res) => {
  const send = (code, obj) => { res.writeHead(code, { "Content-Type": "application/json" }); res.end(JSON.stringify(obj)); };
  if (req.method === "GET" && req.url === "/health") return send(200, { ok: true });
  const endpoint = (req.url || "").replace(/^\//, "").split("?")[0];
  if (req.method !== "POST" || !ALLOWED.has(endpoint)) return send(404, { error: "not found" });
  if (!same(req.headers["x-relay-token"] || "", RELAY_TOKEN)) return send(401, { error: "unauthorized" });
  let raw = ""; req.on("data", c => { raw += c; if (raw.length > 20000) req.destroy(); });
  req.on("end", async () => {
    try {
      const r = await fetch(`https://collecto.cissytech.com/api/${COLLECTO_USERNAME}/${endpoint}`, {
        method: "POST", signal: AbortSignal.timeout(25000),
        headers: { "Content-Type": "application/json", "x-api-key": COLLECTO_API_KEY, Referer: "https://diamondtraders.co", "User-Agent": "diamond-traders/1.0" },
        body: raw || "{}",
      });
      const text = await r.text();
      res.writeHead(r.status, { "Content-Type": "application/json" }); res.end(text);
    } catch (e) { send(502, { error: "upstream unreachable" }); }
  });
}).listen(PORT, "127.0.0.1", () => console.log("relay on " + PORT));
RELAYJS

umask 077
cat > /etc/collecto-relay.env <<EOF
COLLECTO_USERNAME=$CU
COLLECTO_API_KEY=$CK
RELAY_TOKEN=$RT
PORT=8080
EOF
chmod 600 /etc/collecto-relay.env
umask 022

cat > /etc/systemd/system/collecto-relay.service <<'UNIT'
[Unit]
Description=Collecto relay
After=network.target

[Service]
EnvironmentFile=/etc/collecto-relay.env
ExecStart=/usr/bin/env node /opt/collecto-relay/relay.js
Restart=always
User=nobody

[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/caddy/Caddyfile <<EOF
$DOMAIN {
	reverse_proxy 127.0.0.1:8080
}
EOF

ufw allow 22/tcp; ufw allow 80/tcp; ufw allow 443/tcp; ufw --force enable
systemctl daemon-reload
systemctl enable --now collecto-relay
systemctl restart caddy
sleep 3
echo; echo "Local check:"; curl -s http://127.0.0.1:8080/health; echo
echo "Public IP of this server (whitelist this with Collecto):"; curl -s https://api.ipify.org; echo
echo "Done. Once DNS for $DOMAIN points here, test: https://$DOMAIN/health"
