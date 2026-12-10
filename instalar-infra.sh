#!/usr/bin/env bash
# n8n (modo fila) + Postgres + Redis em Docker, ao lado do Psyclinic.
# NÃO mexe no Caddy, no Postgres 18 nem no firewall existentes:
# só acrescenta um bloco para o n8n no Caddyfile atual.
# Uso (como root): bash instalar-infra.sh
set -euo pipefail

DOMINIO="${DOMINIO:-n8n.patryck.com.br}"
FUSO="America/Porto_Velho"
DIR="/opt/infra"
CADDYFILE="/etc/caddy/Caddyfile"

echo ">> Pacotes básicos"
apt-get update -y
apt-get install -y ca-certificates curl openssl

echo ">> Docker"
if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker

mkdir -p "$DIR/backups"
cd "$DIR"

echo ">> Senhas (ficam em $DIR/.env)"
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
    ports:
      - "127.0.0.1:5678:5678"     # só o Caddy local enxerga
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

volumes:
  pg_data:
  redis_data:
  n8n_data:
EOF

echo ">> Backup diário do banco do n8n (03h, guarda 14 dias)"
cat > backup.sh <<'EOF'
#!/usr/bin/env bash
cd /opt/infra && set -a && . ./.env && set +a
docker compose exec -T postgres pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" | gzip > "backups/n8n_$(date +%F).sql.gz"
find backups -name "*.sql.gz" -mtime +14 -delete
EOF
chmod +x backup.sh
( crontab -l 2>/dev/null | grep -v infra/backup.sh; echo "0 3 * * * /opt/infra/backup.sh" ) | crontab -

echo ">> Subindo n8n"
docker compose up -d

echo ">> Caddy: acrescentando $DOMINIO (com cópia de segurança do Caddyfile)"
if ! grep -q "^$DOMINIO" "$CADDYFILE"; then
  cp "$CADDYFILE" "$CADDYFILE.bak.$(date +%F-%H%M)"
  printf '\n%s {\n\treverse_proxy 127.0.0.1:5678\n}\n' "$DOMINIO" >> "$CADDYFILE"
fi
if caddy validate --config "$CADDYFILE" --adapter caddyfile; then
  systemctl reload caddy
else
  echo "Caddyfile inválido — restaurando a cópia" >&2
  cp "$(ls -t $CADDYFILE.bak.* | head -1)" "$CADDYFILE"
  exit 1
fi

sleep 10
docker compose ps
echo
echo "Pronto. Abra https://$DOMINIO e crie a conta de administrador."
echo "GUARDE o arquivo $DIR/.env fora da VPS (sem a N8N_ENCRYPTION_KEY as credenciais do n8n ficam ilegíveis)."
