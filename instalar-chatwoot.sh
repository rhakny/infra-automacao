#!/usr/bin/env bash
# Instala o Chatwoot (painel de atendimento) ao lado do n8n, em /opt/infra.
# Endereço: https://chat.patryck.com.br  (crie antes o registro DNS A "chat" apontando para o IP da VPS)
set -euo pipefail
main() {
  DOMINIO_CHAT="${DOMINIO_CHAT:-chat.patryck.com.br}"
  cd /opt/infra
  if ! systemctl is-active --quiet caddy; then
    echo "ERRO: o Caddy do sistema não está ativo. Rode antes o instalar-psyclinic.sh."; exit 1
  fi

  echo ">> Memória da VPS"
  MEM_MB=$(free -m | awk '/^Mem:/{print $2}')
  echo "   ${MEM_MB} MB de RAM"
  if [ "$MEM_MB" -lt 3500 ]; then
    echo "ATENÇÃO: o Chatwoot precisa de uns 2 GB só para ele. Com menos de 4 GB no total a VPS pode ficar lenta."
  fi

  echo ">> Conferindo o DNS de $DOMINIO_CHAT"
  IP_VPS=$(curl -4 -fsS ifconfig.me || true)
  IP_DNS=$(getent ahostsv4 "$DOMINIO_CHAT" | awk 'NR==1{print $1}' || true)
  if [ -z "$IP_DNS" ] || [ "$IP_DNS" != "$IP_VPS" ]; then
    echo "ERRO: $DOMINIO_CHAT não aponta para esta VPS ($IP_VPS). Crie o registro A 'chat' e rode de novo."; exit 1
  fi

  echo ">> Gerando configuração (chatwoot.env)"
  if [ ! -f chatwoot.env ]; then
    PG_PASS=$(openssl rand -hex 24)
    cat > chatwoot.env <<ENV
SECRET_KEY_BASE=$(openssl rand -hex 64)
FRONTEND_URL=https://$DOMINIO_CHAT
DEFAULT_LOCALE=pt_BR
ENABLE_ACCOUNT_SIGNUP=false
RAILS_ENV=production
NODE_ENV=production
INSTALLATION_ENV=docker
RAILS_LOG_TO_STDOUT=true
POSTGRES_HOST=chatwoot-postgres
POSTGRES_USERNAME=chatwoot
POSTGRES_PASSWORD=$PG_PASS
POSTGRES_DATABASE=chatwoot
REDIS_URL=redis://chatwoot-redis:6379
ACTIVE_STORAGE_SERVICE=local
ENV
    chmod 600 chatwoot.env
  fi
  set -a; . ./chatwoot.env; set +a

  echo ">> Serviços extras (conversor de áudio + Chatwoot)"
  [ -f conversor.py ] || curl -fsSL https://raw.githubusercontent.com/rhakny/infra-automacao/main/conversor.py -o conversor.py
  cat > docker-compose.override.yml <<YAML
x-chatwoot: &chatwoot
  image: chatwoot/chatwoot:latest
  restart: unless-stopped
  env_file: ./chatwoot.env
  volumes: [chatwoot_storage:/app/storage]
  depends_on: [chatwoot-postgres, chatwoot-redis]

services:
  caddy:
    profiles: ["desativado"]
  n8n:
    ports: ["127.0.0.1:5678:5678"]
  conversor:
    image: python:3.12-alpine
    restart: unless-stopped
    command: sh -c "apk add --no-cache ffmpeg >/dev/null && python /app/conversor.py"
    volumes: [./conversor.py:/app/conversor.py:ro]

  chatwoot-postgres:
    image: pgvector/pgvector:pg16
    restart: unless-stopped
    environment:
      POSTGRES_USER: chatwoot
      POSTGRES_PASSWORD: $POSTGRES_PASSWORD
      POSTGRES_DB: chatwoot
    volumes: [chatwoot_pg:/var/lib/postgresql/data]

  chatwoot-redis:
    image: redis:7-alpine
    restart: unless-stopped
    command: ["redis-server", "--appendonly", "yes"]
    volumes: [chatwoot_redis:/data]

  chatwoot:
    <<: *chatwoot
    ports: ["127.0.0.1:3100:3000"]
    entrypoint: docker/entrypoints/rails.sh
    command: ["bundle", "exec", "rails", "s", "-p", "3000", "-b", "0.0.0.0"]

  chatwoot-sidekiq:
    <<: *chatwoot
    command: ["bundle", "exec", "sidekiq", "-C", "config/sidekiq.yml"]

volumes:
  chatwoot_pg: {}
  chatwoot_redis: {}
  chatwoot_storage: {}
YAML

  echo ">> Baixando imagens e preparando o banco (pode levar alguns minutos)"
  docker compose pull chatwoot chatwoot-postgres chatwoot-redis
  docker compose up -d chatwoot-postgres chatwoot-redis
  sleep 15
  docker compose run --rm chatwoot bundle exec rails db:chatwoot_prepare
  docker compose up -d --remove-orphans

  echo ">> HTTPS: adicionando $DOMINIO_CHAT ao Caddy do sistema"
  if ! grep -q "^$DOMINIO_CHAT" /etc/caddy/Caddyfile; then
    printf '\n%s {\n\treverse_proxy 127.0.0.1:3100\n}\n' "$DOMINIO_CHAT" >> /etc/caddy/Caddyfile
  fi
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
  systemctl reload caddy

  sleep 20
  docker compose ps
  echo
  echo "Pronto. Abra https://$DOMINIO_CHAT e crie a conta de administrador."
  echo "GUARDE o arquivo /opt/infra/chatwoot.env fora da VPS."
}
main "$@" </dev/null
