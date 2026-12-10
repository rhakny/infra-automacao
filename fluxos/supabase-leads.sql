-- Tabelas para o fluxo "Leads WhatsApp — Gemini + Supabase"
-- Rodar no Supabase: SQL Editor > New query > colar > Run

create table if not exists public.leads (
  telefone            text primary key,
  nome                text,
  negocio             text,
  dor                 text,
  volume              text,
  status              text not null default 'novo'
                      check (status in ('novo','em_conversa','qualificado','demonstracao_agendada','humano','cliente','perdido')),
  bot_pausado_ate     timestamptz,
  criado_em           timestamptz not null default now(),
  ultima_mensagem_em  timestamptz not null default now()
);

create table if not exists public.mensagens (
  id         bigint generated always as identity primary key,
  telefone   text not null references public.leads(telefone) on delete cascade,
  papel      text not null check (papel in ('cliente','robo','dono')),
  conteudo   text not null,
  wa_msg_id  text unique,          -- evita processar duas vezes quando a Meta reenvia
  criado_em  timestamptz not null default now()
);

create index if not exists mensagens_telefone_data on public.mensagens (telefone, criado_em desc);

-- Bloqueia acesso público. O n8n usa a service_role key, que ignora o RLS.
alter table public.leads     enable row level security;
alter table public.mensagens enable row level security;
