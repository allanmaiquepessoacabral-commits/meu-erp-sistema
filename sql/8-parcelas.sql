-- PASSO 8: parcelas do fiado nas vendas e contas a pagar nas compras.
-- Acrescenta colunas e atualiza funções; nenhum registro existente é alterado.
-- Rode depois do passo 7. Pode ser rodado de novo sem problema.

begin;

-- Vendas: quantidade de parcelas do fiado.
-- Compras: 0 = paga à vista; 1 ou mais = a prazo; vazio = compra anterior a este passo.
alter table public.vendas add column if not exists parcelas integer;
alter table public.compras add column if not exists parcelas integer;
alter table public.financeiro add column if not exists compra_id uuid references public.compras (id);
create index if not exists financeiro_compra_idx on public.financeiro (compra_id);

-- Confere as parcelas e cria uma conta para cada uma.
create or replace function privado.gerar_contas(p_parcelas jsonb, p_total numeric, p_tipo text, p_descricao text,
                                                p_cliente uuid, p_fornecedor uuid, p_venda uuid, p_compra uuid)
returns void language plpgsql security invoker set search_path = '' as $$
declare
  v_qtd  integer := jsonb_array_length(p_parcelas);
  v_soma numeric;
  v_ok   boolean;
begin
  if v_qtd not between 1 and 60 then raise exception 'Informe de 1 a 60 parcelas.'; end if;
  select sum((x ->> 'valor')::numeric),
         bool_and(coalesce((x ->> 'valor')::numeric > 0, false) and coalesce(x ->> 'vencimento', '') <> '')
    into v_soma, v_ok from jsonb_array_elements(p_parcelas) x;
  if not v_ok then raise exception 'Informe o valor e o vencimento de todas as parcelas.'; end if;
  if v_soma <> p_total then raise exception 'A soma das parcelas precisa ser igual ao total.'; end if;
  insert into public.financeiro (tipo, descricao, valor, vencimento, status, cliente_id, fornecedor_id, venda_id, compra_id)
    select p_tipo, p_descricao || case when v_qtd > 1 then ' (' || n || '/' || v_qtd || ')' else '' end,
           (x ->> 'valor')::numeric, (x ->> 'vencimento')::date, 'PENDENTE', p_cliente, p_fornecedor, p_venda, p_compra
    from jsonb_array_elements(p_parcelas) with ordinality as t(x, n);
end $$;
revoke all on function privado.gerar_contas(jsonb, numeric, text, text, uuid, uuid, uuid, uuid) from public, anon;
grant execute on function privado.gerar_contas(jsonb, numeric, text, text, uuid, uuid, uuid, uuid) to authenticated;

-- Iguais às anteriores, agora com as parcelas. O site antigo, que não envia parcelas, continua funcionando.
drop function if exists public.registrar_venda(uuid, numeric, numeric, text, date, jsonb);
create or replace function public.registrar_venda(p_cliente uuid, p_desconto numeric, p_total numeric,
                                                  p_forma text, p_vencimento date, p_itens jsonb,
                                                  p_parcelas jsonb default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_id      uuid := gen_random_uuid();
  v_soma    numeric := 0;
  v_itens   jsonb := '[]';
  v_cliente text;
  v_parcelas jsonb := coalesce(p_parcelas, jsonb_build_array(jsonb_build_object('valor', p_total, 'vencimento', p_vencimento)));
  v_fiado   boolean := p_forma = 'FIADO' and p_total > 0;
  i         record;
  p         record;
begin
  if not privado.tem_perfil() then raise exception 'Seu acesso não permite registrar vendas.'; end if;
  select nome into v_cliente from public.clientes where id = p_cliente;
  if not found then raise exception 'Selecione o cliente.'; end if;
  if p_forma is null or p_forma not in ('PIX', 'DINHEIRO', 'CARTAO', 'FIADO') then raise exception 'Selecione a forma de pagamento.'; end if;
  if v_fiado and p_parcelas is null and p_vencimento is null then raise exception 'Informe o vencimento do fiado.'; end if;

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

  insert into public.vendas (id, cliente_id, desconto, total, forma_pagamento, vencimento, parcelas)
    values (v_id, p_cliente, p_desconto, p_total, p_forma,
            case when v_fiado then (select min(nullif(x ->> 'vencimento', '')::date) from jsonb_array_elements(v_parcelas) x) end,
            case when v_fiado then jsonb_array_length(v_parcelas) end);
  insert into public.vendas_itens (venda_id, produto_id, produto_nome, quantidade, preco_unitario, custo_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco, x.custo
    from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric, custo numeric);
  if v_fiado then
    perform privado.gerar_contas(v_parcelas, p_total, 'RECEBER', 'Fiado: ' || v_cliente, p_cliente, null, v_id, null);
  end if;
  return v_id;
end $$;

drop function if exists public.registrar_compra(uuid, numeric, jsonb);
create or replace function public.registrar_compra(p_fornecedor uuid, p_total numeric, p_itens jsonb,
                                                   p_parcelas jsonb default null)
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

  insert into public.compras (id, fornecedor_id, total, parcelas)
    values (v_id, p_fornecedor, v_soma, jsonb_array_length(p_parcelas));
  insert into public.compras_itens (compra_id, produto_id, produto_nome, quantidade, custo_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric);
  if jsonb_array_length(p_parcelas) > 0 then
    perform privado.gerar_contas(p_parcelas, v_soma, 'PAGAR',
      'Compra: ' || (select nome from public.fornecedores where id = p_fornecedor), null, p_fornecedor, null, v_id);
  end if;
  return v_id;
end $$;

-- Igual à do passo 5, agora cancelando também as contas a pagar da compra.
create or replace function public.cancelar_compra(p_compra uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  i record;
begin
  if not privado.e_admin() then raise exception 'Só um administrador pode cancelar compras.'; end if;
  update public.compras set cancelada_em = now(), cancelada_por = auth.uid()
    where id = p_compra and cancelada_em is null;
  if not found then raise exception 'Esta compra já foi cancelada ou não existe.'; end if;
  for i in select produto_id, min(produto_nome) as nome, sum(quantidade)::integer as qtd from public.compras_itens
           where compra_id = p_compra and produto_id is not null group by produto_id order by produto_id loop
    update public.produtos set estoque = estoque - i.qtd where id = i.produto_id and estoque >= i.qtd;
    if not found then raise exception 'Parte de % já saiu do estoque. A compra não pode ser cancelada.', i.nome; end if;
  end loop;
  update public.financeiro set status = 'CANCELADO' where compra_id = p_compra;
end $$;

revoke all on function public.registrar_venda(uuid, numeric, numeric, text, date, jsonb, jsonb),
  public.registrar_compra(uuid, numeric, jsonb, jsonb) from public, anon;
grant execute on function public.registrar_venda(uuid, numeric, numeric, text, date, jsonb, jsonb),
  public.registrar_compra(uuid, numeric, jsonb, jsonb) to authenticated;

commit;

notify pgrst, 'reload schema';
