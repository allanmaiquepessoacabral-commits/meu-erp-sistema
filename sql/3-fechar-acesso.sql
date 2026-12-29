-- PASSO 3: fecha as tabelas para visitantes.
-- ATENÇÃO: o login antigo para de funcionar assim que isto rodar.
-- Rode somente depois de publicar o novo index.html.
-- Se algo falhar, nada é alterado (tudo roda em uma transação).

begin;

-- Trava: evita deixar o sistema sem nenhum administrador.
do $$
begin
  if not exists (select 1 from public.perfis where perfil = 'Administrador') then
    raise exception 'Cadastre ao menos um Administrador (passo 2) antes de continuar.';
  end if;
end $$;

-- Funções que dizem quem está acessando.
create schema if not exists privado;
grant usage on schema privado to authenticated;

create or replace function privado.tem_perfil() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.perfis where id = auth.uid());
$$;

create or replace function privado.e_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.perfis
                 where id = auth.uid() and perfil = 'Administrador');
$$;

revoke all on function privado.tem_perfil(), privado.e_admin() from public;
grant execute on function privado.tem_perfil(), privado.e_admin() to authenticated;

-- Remove as regras antigas (uma regra aberta esquecida anularia as novas),
-- liga o RLS e tira todas as permissões do site.
do $$
declare
  t text;
  p record;
begin
  foreach t in array array['usuarios', 'produtos', 'clientes', 'vendas',
                           'fornecedores', 'compras', 'financeiro', 'erp_data'] loop
    for p in select policyname from pg_policies
             where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- "usuarios" e "erp_data" ficam sem nenhuma permissão: o site não as usa.

-- Toda a equipe: produtos, clientes e vendas.
grant select, insert, update on public.produtos, public.clientes to authenticated;
grant select, insert on public.vendas to authenticated;

create policy "equipe" on public.produtos for all to authenticated
  using ((select privado.tem_perfil())) with check ((select privado.tem_perfil()));
create policy "equipe" on public.clientes for all to authenticated
  using ((select privado.tem_perfil())) with check ((select privado.tem_perfil()));
create policy "equipe" on public.vendas for all to authenticated
  using ((select privado.tem_perfil())) with check ((select privado.tem_perfil()));

-- Só administradores: fornecedores, compras e financeiro.
grant select, insert, update on public.fornecedores, public.financeiro to authenticated;
grant select, insert on public.compras to authenticated;

create policy "admin" on public.fornecedores for all to authenticated
  using ((select privado.e_admin())) with check ((select privado.e_admin()));
create policy "admin" on public.compras for all to authenticated
  using ((select privado.e_admin())) with check ((select privado.e_admin()));
create policy "admin" on public.financeiro for all to authenticated
  using ((select privado.e_admin())) with check ((select privado.e_admin()));

commit;

-- Conferência: lista outras tabelas do banco que continuam sem RLS.
-- O ideal é não aparecer nenhuma linha.
select tablename as tabela_ainda_aberta
from pg_tables where schemaname = 'public' and not rowsecurity;
