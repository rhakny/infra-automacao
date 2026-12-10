-- Dados do link de pagamento e da confirmação
alter table public.leads add column if not exists valor_implantacao integer;   -- em centavos
alter table public.leads add column if not exists order_nsu text unique;
alter table public.leads add column if not exists link_pagamento text;
alter table public.leads add column if not exists pago_em timestamptz;
