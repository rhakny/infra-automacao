#!/usr/bin/env bash
# Adiciona o serviço "conversor" (PCM -> OGG/Opus) ao lado do n8n, em /opt/infra.
set -euo pipefail
main() {
  cd /opt/infra
  curl -fsSL https://raw.githubusercontent.com/rhakny/infra-automacao/main/conversor.py -o conversor.py
  cat > docker-compose.override.yml <<'YAML'
services:
  conversor:
    image: python:3.12-alpine
    restart: unless-stopped
    command: sh -c "apk add --no-cache ffmpeg >/dev/null && python /app/conversor.py"
    volumes: [./conversor.py:/app/conversor.py:ro]
YAML
  docker compose up -d conversor
  sleep 25
  docker compose ps conversor
  echo "Conversor pronto: o n8n acessa em http://conversor:8000"
}
main "$@" </dev/null
