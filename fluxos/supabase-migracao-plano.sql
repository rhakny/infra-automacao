-- Coluna do plano escolhido e novo status "link_enviado"
alter table public.leads add column if not exists plano text;
alter table public.leads drop constraint if exists leads_status_check;
alter table public.leads add constraint leads_status_check
  check (status in ('novo','em_conversa','qualificado','demonstracao_agendada','link_enviado','humano','cliente','perdido'));
