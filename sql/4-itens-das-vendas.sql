-- PASSO 4: guarda os itens de cada venda e compra.
-- Só acrescenta tabelas e funções; nenhum registro existente é alterado.
-- Rode depois do passo 3 e uma única vez: o passo 5 substitui a função de venda.

begin;

create table if not exists public.vendas_itens (
  id             uuid primary key default gen_random_uuid(),
  venda_id       uuid not null references public.vendas (id) on delete cascade,
  produto_id     uuid references public.produtos (id) on delete set null,
  produto_nome   text not null,
  quantidade     integer not null check (quantidade > 0),
  preco_unitario numeric not null check (preco_unitario >= 0)
);
create index if not exists vendas_itens_venda_idx on public.vendas_itens (venda_id);

create table if not exists public.compras_itens (
  id             uuid primary key default gen_random_uuid(),
  compra_id      uuid not null references public.compras (id) on delete cascade,
  produto_id     uuid references public.produtos (id) on delete set null,
  produto_nome   text not null,
  quantidade     integer not null check (quantidade > 0),
  custo_unitario numeric not null check (custo_unitario >= 0)
);
create index if not exists compras_itens_compra_idx on public.compras_itens (compra_id);

alter table public.vendas_itens enable row level security;
alter table public.compras_itens enable row level security;
revoke all on public.vendas_itens, public.compras_itens from public, anon, authenticated;
grant select, insert on public.vendas_itens, public.compras_itens to authenticated;

drop policy if exists "equipe" on public.vendas_itens;
create policy "equipe" on public.vendas_itens for all to authenticated
  using ((select privado.tem_perfil())) with check ((select privado.tem_perfil()));
drop policy if exists "admin" on public.compras_itens;
create policy "admin" on public.compras_itens for all to authenticated
  using ((select privado.e_admin())) with check ((select privado.e_admin()));

-- Venda, itens e baixa de estoque em uma única operação: ou grava tudo, ou nada.
-- p_itens: [{"produto_id": "...", "quantidade": 2}]. p_total é o valor visto na tela.
create or replace function public.registrar_venda(p_cliente uuid, p_desconto numeric, p_total numeric, p_itens jsonb)
returns uuid language plpgsql security invoker set search_path = '' as $$
declare
  v_id    uuid := gen_random_uuid();
  v_soma  numeric := 0;
  v_itens jsonb := '[]';
  i       record;
  p       record;
begin
  for i in select produto_id, sum(quantidade)::integer as quantidade, min(quantidade) as menor
           from jsonb_to_recordset(p_itens) as x(produto_id uuid, quantidade integer)
           group by produto_id order by produto_id loop
    if i.menor is null or i.menor < 1 then raise exception 'Informe uma quantidade a partir de 1.'; end if;
    update public.produtos set estoque = estoque - i.quantidade
      where id = i.produto_id and estoque >= i.quantidade
      returning nome, preco_venda into p;
    if not found then
      raise exception 'Estoque insuficiente de %. Cancele e abra a venda de novo.',
        coalesce((select nome from public.produtos where id = i.produto_id), 'um produto');
    end if;
    v_soma := v_soma + p.preco_venda * i.quantidade;
    v_itens := v_itens || jsonb_build_object('id', i.produto_id, 'nome', p.nome, 'qtd', i.quantidade, 'preco', p.preco_venda);
  end loop;

  if v_itens = '[]' then raise exception 'Adicione ao menos um produto.'; end if;
  if p_desconto is null or p_desconto < 0 or p_desconto > v_soma then raise exception 'Informe um desconto entre zero e o total da venda.'; end if;
  if p_total is distinct from v_soma - p_desconto then raise exception 'O preço de um produto mudou. Cancele e abra a venda de novo.'; end if;

  insert into public.vendas (id, cliente_id, desconto, total) values (v_id, p_cliente, p_desconto, v_soma - p_desconto);
  insert into public.vendas_itens (venda_id, produto_id, produto_nome, quantidade, preco_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric);
  return v_id;
end $$;

create or replace function public.registrar_compra(p_fornecedor uuid, p_total numeric, p_itens jsonb)
returns uuid language plpgsql security invoker set search_path = '' as $$
declare
  v_id    uuid := gen_random_uuid();
  v_soma  numeric := 0;
  v_itens jsonb := '[]';
  i       record;
  p       record;
begin
  for i in select produto_id, sum(quantidade)::integer as quantidade, min(quantidade) as menor
           from jsonb_to_recordset(p_itens) as x(produto_id uuid, quantidade integer)
           group by produto_id order by produto_id loop
    if i.menor is null or i.menor < 1 then raise exception 'Informe uma quantidade a partir de 1.'; end if;
    update public.produtos set estoque = coalesce(estoque, 0) + i.quantidade
      where id = i.produto_id returning nome, custo into p;
    if not found then raise exception 'Um produto não existe mais. Cancele e abra a compra de novo.'; end if;
    v_soma := v_soma + p.custo * i.quantidade;
    v_itens := v_itens || jsonb_build_object('id', i.produto_id, 'nome', p.nome, 'qtd', i.quantidade, 'preco', p.custo);
  end loop;

  if v_itens = '[]' then raise exception 'Adicione ao menos um produto.'; end if;
  if p_total is distinct from v_soma then raise exception 'O custo de um produto mudou. Cancele e abra a compra de novo.'; end if;

  insert into public.compras (id, fornecedor_id, total) values (v_id, p_fornecedor, v_soma);
  insert into public.compras_itens (compra_id, produto_id, produto_nome, quantidade, custo_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric);
  return v_id;
end $$;

revoke all on function public.registrar_venda(uuid, numeric, numeric, jsonb), public.registrar_compra(uuid, numeric, jsonb) from public, anon;
grant execute on function public.registrar_venda(uuid, numeric, numeric, jsonb), public.registrar_compra(uuid, numeric, jsonb) to authenticated;

commit;

notify pgrst, 'reload schema';
