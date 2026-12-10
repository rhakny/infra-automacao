#!/usr/bin/env bash
# VPS limpa: n8n (fila) + worker + Postgres + Redis + Caddy (HTTPS automático), tudo em Docker.
set -euo pipefail
# Tudo dentro de main(): o bash lê o arquivo inteiro antes de executar (seguro com curl | bash)
main() {
DOMINIO="${DOMINIO:-n8n.patryck.com.br}"; FUSO="America/Porto_Velho"; DIR=/opt/infra

if ss -tln | grep -qE ':(80|443) '; then
  echo "ERRO: as portas 80/443 já estão em uso:"; ss -tlnp | grep -E ':(80|443) '; exit 1
fi

apt-get update -y && apt-get install -y ca-certificates curl ufw openssl
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
ufw allow OpenSSH; ufw allow 80/tcp; ufw allow 443/tcp; ufw --force enable

echo ">> Gerando configuração em $DIR"
mkdir -p $DIR/backups && cd $DIR
[ -f .env ] || { cat > .env <<EOF
DOMINIO=$DOMINIO
FUSO=$FUSO
POSTGRES_USER=n8n
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_DB=n8n
REDIS_PASSWORD=$(openssl rand -hex 24)
N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)
EOF
chmod 600 .env; }

printf '%s {\n\treverse_proxy n8n:5678\n}\n' "$DOMINIO" > Caddyfile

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
  EXECUTIONS_DATA_MAX_AGE: "336"
services:
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
    volumes: [pg_data:/var/lib/postgresql/data]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${POSTGRES_DB}"]
      interval: 10s
      retries: 5
  redis:
    image: redis:7-alpine
    restart: unless-stopped
    command: ["redis-server", "--requirepass", "${REDIS_PASSWORD}", "--appendonly", "yes"]
    volumes: [redis_data:/data]
    healthcheck:
      test: ["CMD", "redis-cli", "-a", "${REDIS_PASSWORD}", "ping"]
      interval: 10s
      retries: 5
  n8n:
    image: n8nio/n8n:latest
    restart: unless-stopped
    environment: *n8n-env
    volumes: [n8n_data:/home/node/.n8n]
    depends_on:
      postgres: {condition: service_healthy}
      redis: {condition: service_healthy}
  n8n-worker:
    image: n8nio/n8n:latest
    restart: unless-stopped
    command: worker
    environment: *n8n-env
    volumes: [n8n_data:/home/node/.n8n]
    depends_on: [n8n]
  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    ports: ["80:80", "443:443"]
    volumes: [./Caddyfile:/etc/caddy/Caddyfile:ro, caddy_data:/data, caddy_config:/config]
    depends_on: [n8n]
volumes: {pg_data: {}, redis_data: {}, n8n_data: {}, caddy_data: {}, caddy_config: {}}
EOF

cat > backup.sh <<'EOF'
#!/usr/bin/env bash
cd /opt/infra && set -a && . ./.env && set +a
docker compose exec -T postgres pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" | gzip > "backups/n8n_$(date +%F).sql.gz"
find backups -name "*.sql.gz" -mtime +14 -delete
EOF
chmod +x backup.sh
command -v crontab >/dev/null || apt-get install -y cron
{ crontab -l 2>/dev/null | grep -v infra/backup.sh || true; echo "0 3 * * * /opt/infra/backup.sh"; } | crontab -
echo ">> Subindo os containers (baixa as imagens na primeira vez)"

docker compose up -d && sleep 20 && docker compose ps
echo; echo "Pronto: https://$DOMINIO  |  Guarde /opt/infra/.env fora da VPS."
}
main "$@" </dev/null
