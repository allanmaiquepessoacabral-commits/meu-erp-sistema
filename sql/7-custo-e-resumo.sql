-- PASSO 7: custo dos produtos vendidos (CMV) e resumo do dashboard.
-- Acrescenta uma coluna e uma função; nenhuma venda existente é alterada.
-- Rode depois do passo 5. Pode ser rodado de novo sem problema.

begin;

-- Custo do produto no momento da venda. Vazio = venda anterior a este passo.
alter table public.vendas_itens add column if not exists custo_unitario numeric;

-- Igual à do passo 5, agora guardando também o custo.
create or replace function public.registrar_venda(p_cliente uuid, p_desconto numeric, p_total numeric,
                                                  p_forma text, p_vencimento date, p_itens jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_id      uuid := gen_random_uuid();
  v_soma    numeric := 0;
  v_itens   jsonb := '[]';
  v_cliente text;
  i         record;
  p         record;
begin
  if not privado.tem_perfil() then raise exception 'Seu acesso não permite registrar vendas.'; end if;
  select nome into v_cliente from public.clientes where id = p_cliente;
  if not found then raise exception 'Selecione o cliente.'; end if;
  if p_forma is null or p_forma not in ('PIX', 'DINHEIRO', 'CARTAO', 'FIADO') then raise exception 'Selecione a forma de pagamento.'; end if;
  if p_forma = 'FIADO' and p_vencimento is null then raise exception 'Informe o vencimento do fiado.'; end if;

  for i in select produto_id, sum(quantidade)::integer as quantidade, min(quantidade) as menor
           from jsonb_to_recordset(p_itens) as x(produto_id uuid, quantidade integer)
           group by produto_id order by produto_id loop
    if i.menor is null or i.menor < 1 then raise exception 'Informe uma quantidade a partir de 1.'; end if;
    update public.produtos set estoque = estoque - i.quantidade
      where id = i.produto_id and estoque >= i.quantidade
      returning nome, preco_venda, custo into p;
    if not found then
      raise exception 'Estoque insuficiente de %. Cancele e abra a venda de novo.',
        coalesce((select nome from public.produtos where id = i.produto_id), 'um produto');
    end if;
    v_soma := v_soma + p.preco_venda * i.quantidade;
    v_itens := v_itens || jsonb_build_object('id', i.produto_id, 'nome', p.nome, 'qtd', i.quantidade, 'preco', p.preco_venda, 'custo', p.custo);
  end loop;

  if v_itens = '[]' then raise exception 'Adicione ao menos um produto.'; end if;
  if p_desconto is null or p_desconto < 0 or p_desconto > v_soma then raise exception 'Informe um desconto entre zero e o total da venda.'; end if;
  if p_total is distinct from v_soma - p_desconto then raise exception 'O preço de um produto mudou. Cancele e abra a venda de novo.'; end if;

  insert into public.vendas (id, cliente_id, desconto, total, forma_pagamento, vencimento)
    values (v_id, p_cliente, p_desconto, p_total, p_forma, case when p_forma = 'FIADO' then p_vencimento end);
  insert into public.vendas_itens (venda_id, produto_id, produto_nome, quantidade, preco_unitario, custo_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco, x.custo
    from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric, custo numeric);
  if p_forma = 'FIADO' and p_total > 0 then
    insert into public.financeiro (tipo, descricao, valor, vencimento, status, cliente_id, venda_id)
      values ('RECEBER', 'Fiado: ' || v_cliente, p_total, p_vencimento, 'PENDENTE', p_cliente, v_id);
  end if;
  return v_id;
end $$;

-- Vendas e compras canceladas não entram. As regras de acesso de quem consulta continuam valendo.
create or replace function public.resumo_periodo(p_inicio timestamptz, p_fim timestamptz)
returns json language sql stable set search_path = '' as $$
  select json_build_object(
    'faturamento', coalesce(sum(v.total), 0),
    'cmv', coalesce(sum(c.cmv), 0),
    'sem_custo', count(*) filter (where c.incompleto),
    'sem_custo_total', coalesce(sum(v.total) filter (where c.incompleto), 0),
    'compras', (select coalesce(sum(k.total), 0) from public.compras k
                where k.cancelada_em is null
                  and (p_inicio is null or k.criado_em >= p_inicio) and (p_fim is null or k.criado_em < p_fim)))
  from public.vendas v
  cross join lateral (
    select sum(i.quantidade * i.custo_unitario) as cmv,
           count(*) = 0 or bool_or(i.custo_unitario is null) as incompleto
    from public.vendas_itens i where i.venda_id = v.id) c
  where v.cancelada_em is null
    and (p_inicio is null or v.criado_em >= p_inicio) and (p_fim is null or v.criado_em < p_fim)
$$;

revoke all on function public.resumo_periodo(timestamptz, timestamptz) from public, anon;
grant execute on function public.resumo_periodo(timestamptz, timestamptz) to authenticated;

commit;

notify pgrst, 'reload schema';
