#!/usr/bin/env bash
# Usage: DATABASE_URL=postgres://... tests/e2e.sh   (a scratch PostgreSQL 18 database, Node 22+, psql)
set -euo pipefail
cd "$(dirname "$0")/.."
: "${DATABASE_URL:?set DATABASE_URL}"
cargo build
tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; rm -rf "$tmp"' EXIT
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/key.pem" 2>/dev/null
node -e '
  const [key, out] = process.argv.slice(1);
  const fs = require("fs");
  fs.writeFileSync(out, JSON.stringify({
    project_id: "fake", client_email: "push@fake", private_key: fs.readFileSync(key, "utf8"),
    token_uri: "http://127.0.0.1:19099/fcm-token",
  }));' "$tmp/key.pem" "$tmp/fcm.json"
export JWT_SECRET=test-only-secret-test-only-secret-1234 UPLOAD_DIR="$tmp/uploads" \
  PUBLIC_URL=http://localhost:18080 ALLOW_PRIVATE_URLS=1 \
  SMTP_URL=smtp://127.0.0.1:19025 MAIL_FROM='Maru <maru@example.com>' \
  GOOGLE_CLIENT_ID=google-client GOOGLE_CLIENT_SECRET=x GOOGLE_TOKEN_URL=http://127.0.0.1:19099/google \
  FCM_SERVICE_ACCOUNT="$tmp/fcm.json" FCM_API_URL=http://127.0.0.1:19099 \
  ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:19099 AI_DAILY_LIMIT=12 \
  LIVEKIT_URL=ws://media.invalid LIVEKIT_API_URL=http://127.0.0.1:19099 \
  LIVEKIT_API_KEY=devkey LIVEKIT_API_SECRET=secret-secret-secret-secret-secret-1
for port in 18080 18081; do
  BIND_ADDR=127.0.0.1:$port NO_PROXY='*' ./target/debug/slack-backend > "$tmp/$port.log" 2>&1 &
  for _ in $(seq 50); do curl -sf --noproxy '*' "localhost:$port/health" >/dev/null && break; sleep .2; done
done
node --test tests/e2e.mjs || { grep -hE 'ERROR|WARN|panic' "$tmp"/*.log | tail -30; exit 1; }
