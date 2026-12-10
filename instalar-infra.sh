#!/usr/bin/env bash
# Infraestrutura de automação — n8n (modo fila) + Postgres + Redis + Caddy (HTTPS automático)
# Rodar como root numa VPS Ubuntu 24.04 RECÉM-REINSTALADA, depois do backup.
# Uso: bash instalar-infra.sh
set -euo pipefail

DOMINIO="${DOMINIO:-n8n.patryck.com.br}"
FUSO="America/Porto_Velho"
DIR="/opt/infra"

echo ">> Atualizando o sistema"
apt-get update -y && apt-get upgrade -y
apt-get install -y ca-certificates curl ufw openssl

echo ">> Instalando Docker"
if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker

echo ">> Firewall: só SSH, 80 e 443"
ufw allow OpenSSH
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

mkdir -p "$DIR"/{backups,caddy_data,caddy_config}
cd "$DIR"

echo ">> Gerando senhas (ficam em $DIR/.env)"
if [ ! -f .env ]; then
cat > .env <<EOF
DOMINIO=$DOMINIO
FUSO=$FUSO
POSTGRES_USER=n8n
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_DB=n8n
REDIS_PASSWORD=$(openssl rand -hex 24)
N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)
EOF
chmod 600 .env
fi

cat > Caddyfile <<EOF
$DOMINIO {
  reverse_proxy n8n:5678
}
EOF

cat > docker-compose.yml <<'EOF'
x-n8n-env: &n8n-env
  DB_TYPE: postgresdb
  DB_POSTGRESDB_HOST: postgres
  DB_POSTGRESDB_DATABASE: ${POSTGRES_DB}
  DB_POSTGRESDB_USER: ${POSTGRES_USER}
  DB_POSTGRESDB_PASSWORD: ${POSTGRES_PASSWORD}
  EXECUTIONS_MODE: queue
  QUEUE_BULL_REDIS_HOST: redis
  QUEUE_BULL_REDIS_PASSWORD: ${REDIS_PASSWORD}
  QUEUE_HEALTH_CHECK_ACTIVE: "true"
  N8N_ENCRYPTION_KEY: ${N8N_ENCRYPTION_KEY}
  N8N_HOST: ${DOMINIO}
  N8N_PROTOCOL: https
  N8N_PROXY_HOPS: "1"
  WEBHOOK_URL: https://${DOMINIO}/
  GENERIC_TIMEZONE: ${FUSO}
  TZ: ${FUSO}
  N8N_RUNNERS_ENABLED: "true"
  N8N_DIAGNOSTICS_ENABLED: "false"
  EXECUTIONS_DATA_PRUNE: "true"
  EXECUTIONS_DATA_MAX_AGE: "336"   # apaga histórico de execuções após 14 dias (LGPD)

services:
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes:
      - pg_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 10s
      retries: 5

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    command: ["redis-server", "--requirepass", "${REDIS_PASSWORD}", "--appendonly", "yes"]
    volumes:
      - redis_data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "-a", "${REDIS_PASSWORD}", "ping"]
      interval: 10s
      retries: 5

  n8n:
    image: n8nio/n8n:latest
    restart: unless-stopped
    environment: *n8n-env
    volumes:
      - n8n_data:/home/node/.n8n
    depends_on:
      postgres: { condition: service_healthy }
      redis: { condition: service_healthy }

  n8n-worker:
    image: n8nio/n8n:latest
    restart: unless-stopped
    command: worker
    environment: *n8n-env
    volumes:
      - n8n_data:/home/node/.n8n
    depends_on:
      - n8n

  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy_data:/data
      - ./caddy_config:/config
    depends_on:
      - n8n

volumes:
  pg_data:
  redis_data:
  n8n_data:
EOF

echo ">> Backup diário do banco (03h, guarda 14 dias)"
cat > backup.sh <<'EOF'
#!/usr/bin/env bash
cd /opt/infra && set -a && . ./.env && set +a
docker compose exec -T postgres pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" | gzip > "backups/n8n_$(date +%F).sql.gz"
find backups -name "*.sql.gz" -mtime +14 -delete
EOF
chmod +x backup.sh
( crontab -l 2>/dev/null | grep -v infra/backup.sh; echo "0 3 * * * /opt/infra/backup.sh" ) | crontab -

echo ">> Subindo os serviços"
docker compose up -d
sleep 15
docker compose ps

echo
echo "Pronto. Abra https://$DOMINIO e crie a conta de administrador."
echo "GUARDE em local seguro o arquivo $DIR/.env (sem a N8N_ENCRYPTION_KEY as credenciais salvas no n8n ficam ilegíveis)."
