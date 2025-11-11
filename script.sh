#!/bin/bash
set -euxo pipefail

APP_DIR="/opt/fastapi-app"
USER_NAME="azureuser"
TRAEFIK_PASSWORD="Admin@123"  # ⚠️ Change this before deploying!

# ---------------------------------------------------------------------------
# 1. Install Docker (official repo, Ubuntu 24.04)
# ---------------------------------------------------------------------------
apt-get remove -y docker docker-engine docker.io containerd runc || true
apt-get update -y
apt-get install -y ca-certificates curl gnupg git python3 python3-pip

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
| tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable docker
systemctl restart docker

if ! id -nG "$USER_NAME" | grep -qw docker; then
  usermod -aG docker "$USER_NAME"
fi

# ---------------------------------------------------------------------------
# 2. Clone or update FastAPI repo
# ---------------------------------------------------------------------------
mkdir -p "$APP_DIR"
cd "$APP_DIR"

if [ ! -d .git ]; then
  git clone https://github.com/fastapi/full-stack-fastapi-template.git .
else
  git pull
fi

# ---------------------------------------------------------------------------
# 3. Validate Traefik password and generate bcrypt hash
# ---------------------------------------------------------------------------
if [[ "$TRAEFIK_PASSWORD" == "AdminPass123" ]]; then
  echo "❌ ERROR: Default Traefik password in use. Please change it!"
  exit 1
fi

HASHED_PASSWORD=$(python3 - <<'PYCODE'
import bcrypt, os
pwd = os.environ.get("TRAEFIK_PASSWORD", "AdminPass123").encode()
print(bcrypt.hashpw(pwd, bcrypt.gensalt()).decode())
PYCODE
)

# ---------------------------------------------------------------------------
# 4. Create .env.prod with all required variables
# ---------------------------------------------------------------------------
echo "Creating .env.prod file..."
cat > "$APP_DIR/.env.prod" <<EOF
PROJECT_NAME=FastAPI-App
STACK_NAME=fastapi-stack
DOMAIN=$(hostname -f)
TRAEFIK_TAG=fastapi-stack
TRAEFIK_PUBLIC_NETWORK=traefik-public
SECRET_KEY=$(python3 -c "import secrets; print(secrets.token_urlsafe(32))")
FIRST_SUPERUSER=admin@example.com
FIRST_SUPERUSER_PASSWORD=StrongPassword123
FIRST_SUPERUSER_EMAIL=admin@example.com
USERS_OPEN_REGISTRATION=false

POSTGRES_SERVER=db
POSTGRES_PORT=5432
POSTGRES_DB=app
POSTGRES_USER=postgres
POSTGRES_PASSWORD=SuperSecurePass123
POSTGRES_VERSION=17

BACKEND_CORS_ORIGINS=["https://$(hostname -f)","http://localhost"]
SERVER_HOST=https://$(hostname -f)
FRONTEND_HOST=https://$(hostname -f)
EMAIL=admin@example.com
USERNAME=$USER_NAME
ENVIRONMENT=production

SMTP_TLS=True
SMTP_PORT=587
SMTP_HOST=
SMTP_USER=
SMTP_PASSWORD=
EMAILS_FROM_EMAIL=info@example.com

DOCKER_IMAGE_BACKEND=backend
DOCKER_IMAGE_FRONTEND=frontend
HASHED_PASSWORD=$HASHED_PASSWORD
EOF

chmod 600 "$APP_DIR/.env.prod"
echo "✅ .env.prod created successfully."

# ---------------------------------------------------------------------------
# 5. Ensure Traefik external network exists
# ---------------------------------------------------------------------------
if ! docker network ls | grep -q "traefik-public"; then
  docker network create traefik-public
  echo "✅ Created external network: traefik-public"
else
  echo "ℹ️ Network traefik-public already exists."
fi

# ---------------------------------------------------------------------------
# 6. Build backend & frontend sequentially
# ---------------------------------------------------------------------------
docker compose build backend
docker compose build frontend

# ---------------------------------------------------------------------------
# 7. Deploy stack
# ---------------------------------------------------------------------------
docker compose --env-file "$APP_DIR/.env.prod" -f docker-compose.yml -f docker-compose.override.yml up -d
# ---------------------------------------------------------------------------
# 8. Auto-restart setup on reboot
# ---------------------------------------------------------------------------
cat > /usr/local/bin/start-fastapi.sh <<'EOS'
#!/bin/bash
cd /opt/fastapi-app
docker compose --env-file .env.prod -f docker-compose.yml -f docker-compose.override.yml up -d
EOS

chmod +x /usr/local/bin/start-fastapi.sh
echo "@reboot root /usr/local/bin/start-fastapi.sh" > /etc/cron.d/fastapi-autostart
chmod 644 /etc/cron.d/fastapi-autostart

# ---------------------------------------------------------------------------
# 9. Health check (with retries)
# ---------------------------------------------------------------------------
echo "Waiting for FastAPI backend to start..."
for i in {1..10}; do
  if curl -fs http://localhost/api/health | grep -q "ok"; then
    echo "✅ FastAPI backend is healthy."
    break
  fi
  echo "⏳ Attempt $i: backend not ready yet..."
  sleep 5
done

if ! curl -fs http://localhost/api/health | grep -q "ok"; then
  echo "⚠️ Backend health check failed. Use: docker compose logs backend"
fi

echo "✅ Deployment complete."
echo "Traefik dashboard -> user: $USER_NAME | password: $TRAEFIK_PASSWORD"
echo "Run 'docker ps' to verify containers."
