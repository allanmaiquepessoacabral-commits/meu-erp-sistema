-- PASSO 1: cria a tabela de perfis. Não altera nada do sistema atual.
-- Rode no Supabase em: SQL Editor > New query > Run.

begin;

create table if not exists public.perfis (
  id     uuid primary key references auth.users (id) on delete cascade,
  nome   text not null,
  perfil text not null default 'Empregado'
         check (perfil in ('Administrador', 'Empregado'))
);

alter table public.perfis enable row level security;
revoke all on public.perfis from anon, authenticated;
grant select on public.perfis to authenticated;

-- Cada pessoa lê só o próprio perfil. Ninguém altera perfis pelo site.
drop policy if exists "ler o proprio perfil" on public.perfis;
create policy "ler o proprio perfil" on public.perfis
  for select to authenticated using (id = (select auth.uid()));

commit;
