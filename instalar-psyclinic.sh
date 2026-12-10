#!/usr/bin/env bash
# PsyClinic numa VPS Ubuntu: Postgres 18 (só local), API Node (systemd) e site, atrás do Caddy do sistema.
# Se o n8n (/opt/infra) estiver na mesma VPS, ele passa a usar esse mesmo Caddy.
# Uso (root):  bash instalar-psyclinic.sh
# Rodar de novo é seguro: o que já existe é mantido (banco, senhas, código).
set -euo pipefail
main() {
  EMAIL_ADMIN="${EMAIL_ADMIN:-rhaknyaraujo@gmail.com}"
  INFINITEPAY_HANDLE="${INFINITEPAY_HANDLE:-araujodigital}"
  REPO=git@github.com:rhakny/psyclinic.git
  DIR=/opt/psyclinic
  ENV_DIR=/etc/psyclinic
  DB=psyclinic
  CHAVE=/root/.ssh/psyclinic_deploy
  export DEBIAN_FRONTEND=noninteractive

  echo "== 1/9 Pacotes (git, Caddy, Node 22, Postgres 18)"
  apt-get update -q
  apt-get install -yq curl ca-certificates gnupg git caddy ufw openssl
  if ! command -v node >/dev/null || [ "$(node -v | tr -d v | cut -d. -f1)" -lt 22 ]; then
    UBUNTU_NODE=$(apt-cache policy nodejs | awk '/Candidate:/ {print $2}' | sed 's/^[0-9]*://' | cut -d. -f1)
    if [ "${UBUNTU_NODE:-0}" -ge 22 ] 2>/dev/null; then apt-get install -yq nodejs npm
    else curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt-get install -yq nodejs; fi
  fi
  if ! dpkg -s postgresql-18 >/dev/null 2>&1; then
    install -d /usr/share/postgresql-common/pgdg
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
    . /etc/os-release
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list
    apt-get update -q
    apt-get install -yq postgresql-18
  fi
  echo "   node $(node -v), $(psql --version)"

  echo "== 2/9 Acesso ao código (chave de deploy só de leitura)"
  install -d -m 700 /root/.ssh
  [ -f "$CHAVE" ] || ssh-keygen -t ed25519 -N "" -C "psyclinic-vps" -f "$CHAVE" >/dev/null
  ssh-keyscan -t ed25519 github.com >> /root/.ssh/known_hosts 2>/dev/null
  cat > /root/.ssh/config.psyclinic <<CFG
Host github.com
  IdentityFile $CHAVE
  IdentitiesOnly yes
CFG
  grep -q "config.psyclinic" /root/.ssh/config 2>/dev/null || { touch /root/.ssh/config; sed -i '1i Include /root/.ssh/config.psyclinic' /root/.ssh/config; }
  chmod 600 /root/.ssh/config /root/.ssh/config.psyclinic
  if ! git ls-remote "$REPO" >/dev/null 2>&1; then
    echo
    echo "FALTA UM PASSO: cadastre esta chave no GitHub e rode o script de novo."
    echo "1) Abra: https://github.com/rhakny/psyclinic/settings/keys/new"
    echo "2) Title: VPS   |   Key: cole a linha abaixo   |   NÃO marque 'Allow write access'"
    echo "----------------------------------------------------------------"
    cat "$CHAVE.pub"
    echo "----------------------------------------------------------------"
    exit 2
  fi
  if [ -d "$DIR/.git" ]; then git -C "$DIR" pull --ff-only; else git clone "$REPO" "$DIR"; fi
  git config --global --add safe.directory "$DIR"

  echo "== 3/9 Banco (só conexões locais, senha SCRAM)"
  CONF=/etc/postgresql/18/main
  cat > "$CONF/conf.d/psyclinic.conf" <<PGC
listen_addresses = 'localhost'
password_encryption = scram-sha-256
timezone = 'UTC'
idle_in_transaction_session_timeout = '60s'
PGC
  systemctl restart postgresql
  CRED=/root/psyclinic-credenciais.txt
  if ! sudo -u postgres psql -Atc "select 1 from pg_database where datname='$DB'" | grep -q 1; then
    OWNER_PW=$(openssl rand -hex 20); APP_PW=$(openssl rand -hex 20)
    sudo -u postgres psql -X -q -v ON_ERROR_STOP=1 <<SQL
do \$\$ begin
  if not exists (select 1 from pg_roles where rolname='psyclinic_owner') then create role psyclinic_owner login bypassrls; end if;
  if not exists (select 1 from pg_roles where rolname='psy_app') then create role psy_app login nobypassrls; end if;
  if not exists (select 1 from pg_roles where rolname='neondb_owner') then create role neondb_owner nologin; end if;
end \$\$;
alter role psyclinic_owner password '$OWNER_PW';
alter role psy_app password '$APP_PW';
create database $DB owner psyclinic_owner;
\c $DB
revoke all on schema public from public;
alter schema public owner to psyclinic_owner;
grant usage on schema public to psy_app;
SQL
    umask 077
    printf 'DONO: postgres://psyclinic_owner:%s@127.0.0.1:5432/%s\nAPP: postgres://psy_app:%s@127.0.0.1:5432/%s\n' "$OWNER_PW" "$DB" "$APP_PW" "$DB" > "$CRED"
    umask 022
  fi
  APP_URL_DB=$(awk '/^APP:/{print $2}' "$CRED")

  echo "== 4/9 Migrações"
  psql_db() { sudo -u postgres psql -X -q -v ON_ERROR_STOP=1 -d "$DB" "$@"; }
  if ! psql_db -Atc "select to_regclass('public.schema_migrations') is not null" | grep -q t; then
    psql_db -c "create table schema_migrations (nome text primary key, aplicada_em timestamptz not null default now())" \
            -c "alter table schema_migrations owner to psyclinic_owner"
  fi
  for f in "$DIR"/db/migrations/0*.sql; do
    n=$(basename "$f")
    if [ -z "$(psql_db -Atc "select 1 from schema_migrations where nome = '$n'")" ]; then
      echo "   aplicando $n"
      psql_db -1 -c "set role psyclinic_owner" -f "$f" -c "insert into schema_migrations (nome) values ('$n')"
    fi
  done

  echo "== 5/9 Variáveis do app ($ENV_DIR/env)"
  id psyclinic >/dev/null 2>&1 || useradd --system --home "$DIR" --shell /usr/sbin/nologin psyclinic
  install -d -m 750 -o root -g psyclinic "$ENV_DIR"
  if [ ! -f "$ENV_DIR/env" ]; then
    umask 077
    cat > "$ENV_DIR/env" <<ENV
NODE_ENV=production
PORT=3000
HOST=127.0.0.1
DATABASE_URL=$APP_URL_DB
DATABASE_DRIVER=postgres
DATABASE_SSL=disable
DATABASE_POOL_MAX=10
APP_URL=https://app.psyclinic.com.br
BETTER_AUTH_URL=https://app.psyclinic.com.br
BETTER_AUTH_SECRET=$(openssl rand -hex 32)
APP_SECRET=$(openssl rand -hex 32)
CRON_SECRET=$(openssl rand -hex 24)
INFINITEPAY_HANDLE=$INFINITEPAY_HANDLE
ADMIN_EMAILS=$EMAIL_ADMIN
SIGNUP_ALLOWLIST=$EMAIL_ADMIN
EMAIL_FROM="Psyclinic <lembretes@psyclinic.com.br>"
# Preencha quando tiver (depois: systemctl restart psyclinic)
RESEND_API_KEY=
GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
WHATSAPP_TOKEN=
WHATSAPP_PHONE_NUMBER_ID=
WHATSAPP_APP_SECRET=
WHATSAPP_VERIFY_TOKEN=
WHATSAPP_API_VERSION=v25.0
ENV
    umask 022
  fi
  chown root:psyclinic "$ENV_DIR/env"; chmod 640 "$ENV_DIR/env"

  echo "== 6/9 Build do site e da API (alguns minutos)"
  cd "$DIR"
  npm ci --no-audit --no-fund
  npm run build
  npm run build:server
  chown -R psyclinic:psyclinic "$DIR"; chmod 755 "$DIR"; chmod -R a+rX "$DIR/dist"

  echo "== 7/9 Serviços (API, lembretes diários, publicação automática)"
  cat > /etc/systemd/system/psyclinic.service <<UNIT
[Unit]
Description=PsyClinic API
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=psyclinic
WorkingDirectory=$DIR
EnvironmentFile=$ENV_DIR/env
ExecStart=/usr/bin/node $DIR/dist-server/server.mjs
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$DIR

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/psyclinic-lembretes.service <<UNIT
[Unit]
Description=PsyClinic: lembretes diários
[Service]
Type=oneshot
EnvironmentFile=$ENV_DIR/env
ExecStart=/bin/sh -c 'curl -fsS -H "Authorization: Bearer \$CRON_SECRET" http://127.0.0.1:3000/api/cron/reminders'
UNIT
  cat > /etc/systemd/system/psyclinic-lembretes.timer <<'UNIT'
[Unit]
Description=PsyClinic: lembretes às 12:00 UTC
[Timer]
OnCalendar=*-*-* 12:00:00 UTC
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now psyclinic.service psyclinic-lembretes.timer
  systemctl restart psyclinic.service
  bash "$DIR/scripts/vps/5-ativar-auto-atualizar.sh" >/dev/null 2>&1 || echo "   (publicação automática: ative depois com scripts/vps/5-ativar-auto-atualizar.sh)"
  sleep 4
  curl -fsS http://127.0.0.1:3000/healthz >/dev/null && echo "   API no ar"

  echo "== 8/9 Caddy do sistema para todos os domínios"
  install -d -m 755 /var/www/acme
  sed "s|__DIR__|$DIR|g" "$DIR/scripts/vps/Caddyfile" | sed '/^# Só HTTP: renovação/,$d' > /etc/caddy/Caddyfile.novo
  if [ -f /opt/infra/docker-compose.yml ]; then
    echo "   n8n encontrado em /opt/infra: passando para o Caddy do sistema"
    DOMINIO_N8N=$(awk -F= '/^DOMINIO=/{print $2}' /opt/infra/.env)
    cd /opt/infra
    {
      echo "services:"
      echo "  caddy:"
      echo "    profiles: [\"desativado\"]"
      echo "  n8n:"
      echo "    ports: [\"127.0.0.1:5678:5678\"]"
      if [ -f conversor.py ]; then
        echo "  conversor:"
        echo "    image: python:3.12-alpine"
        echo "    restart: unless-stopped"
        echo "    command: sh -c \"apk add --no-cache ffmpeg >/dev/null && python /app/conversor.py\""
        echo "    volumes: [./conversor.py:/app/conversor.py:ro]"
      fi
    } > docker-compose.override.yml
    docker compose stop caddy >/dev/null 2>&1 || true
    docker compose rm -f caddy >/dev/null 2>&1 || true
    docker compose up -d --remove-orphans
    printf '\n%s {\n\treverse_proxy 127.0.0.1:5678\n}\n' "$DOMINIO_N8N" >> /etc/caddy/Caddyfile.novo
    cd "$DIR"
  fi
  caddy validate --config /etc/caddy/Caddyfile.novo --adapter caddyfile
  mv /etc/caddy/Caddyfile.novo /etc/caddy/Caddyfile
  ufw allow OpenSSH >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
  ufw delete allow 5432/tcp >/dev/null 2>&1 || true
  ufw --force enable >/dev/null
  systemctl enable caddy >/dev/null 2>&1
  systemctl restart caddy

  echo "== 9/9 Conferindo"
  IP=$(curl -4 -fsS ifconfig.me || true)
  for d in psyclinic.com.br app.psyclinic.com.br www.psyclinic.com.br; do
    r=$(getent ahostsv4 "$d" | awk 'NR==1{print $1}')
    [ "$r" = "$IP" ] && echo "   DNS ok: $d" || echo "   ATENÇÃO: $d aponta para '${r:-nada}', e não para esta VPS ($IP)"
  done
  sleep 5
  curl -s -o /dev/null -w "   https://app.psyclinic.com.br -> %{http_code}\n" https://app.psyclinic.com.br/ || true
  echo
  echo "Pronto. Cadastro liberado só para: $EMAIL_ADMIN"
  echo "Senhas do banco em /root/psyclinic-credenciais.txt; variáveis em $ENV_DIR/env (guarde cópias fora da VPS)."
  if ! grep -q '^RESEND_API_KEY=.\+' "$ENV_DIR/env"; then
    echo
    echo "Sem RESEND_API_KEY o e-mail de verificação não sai. Depois de criar a sua conta, libere-a com:"
    echo "  sudo -u postgres psql -d $DB -c \"update auth_users set \\\"emailVerified\\\" = true where email = '$EMAIL_ADMIN'\""
  fi
}
main "$@" </dev/null
