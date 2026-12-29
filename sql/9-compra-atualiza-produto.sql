-- PASSO 9: a compra atualiza quantidade, custo e preço de venda do produto.
-- Acrescenta colunas e atualiza duas funções; nenhum registro existente é alterado.
-- Rode depois do passo 8. Pode ser rodado de novo sem problema.

begin;

-- Valores do produto antes e depois da compra, para desfazer se ela for cancelada.
alter table public.compras_itens
  add column if not exists custo_anterior numeric,
  add column if not exists preco_venda numeric,
  add column if not exists preco_anterior numeric;

-- Cada item pode trazer custo e preco_venda; sem eles, valem os do cadastro.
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
  for i in select produto_id, sum(quantidade)::integer as quantidade, min(quantidade) as menor,
                  min(custo) as custo, max(custo) as custo_maior, min(preco_venda) as preco, max(preco_venda) as preco_maior
           from jsonb_to_recordset(p_itens) as x(produto_id uuid, quantidade integer, custo numeric, preco_venda numeric)
           group by produto_id order by produto_id loop
    if i.menor is null or i.menor < 1 then raise exception 'Informe uma quantidade a partir de 1.'; end if;
    if i.custo < 0 or i.preco < 0 then raise exception 'Informe valores a partir de zero.'; end if;
    if i.custo <> i.custo_maior or i.preco <> i.preco_maior then raise exception 'O mesmo produto está com valores diferentes.'; end if;
    select nome, custo, preco_venda into p from public.produtos where id = i.produto_id for update;
    if not found then raise exception 'Um produto não existe mais. Cancele e abra a compra de novo.'; end if;
    update public.produtos
      set estoque = coalesce(estoque, 0) + i.quantidade,
          custo = coalesce(round(i.custo, 2), custo),
          preco_venda = coalesce(round(i.preco, 2), preco_venda)
      where id = i.produto_id;
    v_soma := v_soma + coalesce(round(i.custo, 2), p.custo) * i.quantidade;
    v_itens := v_itens || jsonb_build_object('id', i.produto_id, 'nome', p.nome, 'qtd', i.quantidade,
      'custo', coalesce(round(i.custo, 2), p.custo), 'custo_antes', p.custo,
      'preco', coalesce(round(i.preco, 2), p.preco_venda), 'preco_antes', p.preco_venda);
  end loop;

  if v_itens = '[]' then raise exception 'Adicione ao menos um produto.'; end if;
  if p_total is distinct from v_soma then raise exception 'O custo de um produto mudou. Cancele e abra a compra de novo.'; end if;

  insert into public.compras (id, fornecedor_id, total, parcelas)
    values (v_id, p_fornecedor, v_soma, jsonb_array_length(p_parcelas));
  insert into public.compras_itens (compra_id, produto_id, produto_nome, quantidade, custo_unitario, custo_anterior, preco_venda, preco_anterior)
    select v_id, x.id, x.nome, x.qtd, x.custo, x.custo_antes, x.preco, x.preco_antes
    from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, custo numeric, custo_antes numeric, preco numeric, preco_antes numeric);
  if jsonb_array_length(p_parcelas) > 0 then
    perform privado.gerar_contas(p_parcelas, v_soma, 'PAGAR',
      'Compra: ' || (select nome from public.fornecedores where id = p_fornecedor), null, p_fornecedor, null, v_id);
  end if;
  return v_id;
end $$;

-- Cancelar devolve também o custo e o preço de antes, se nada os mudou depois desta compra.
create or replace function public.cancelar_compra(p_compra uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_data  timestamptz;
  v_ultima boolean;
  i       record;
begin
  if not privado.e_admin() then raise exception 'Só um administrador pode cancelar compras.'; end if;
  update public.compras set cancelada_em = now(), cancelada_por = auth.uid()
    where id = p_compra and cancelada_em is null returning criado_em into v_data;
  if not found then raise exception 'Esta compra já foi cancelada ou não existe.'; end if;
  for i in select produto_id, min(produto_nome) as nome, sum(quantidade)::integer as qtd,
                  max(custo_unitario) as custo, max(custo_anterior) as custo_antes,
                  max(preco_venda) as preco, max(preco_anterior) as preco_antes
           from public.compras_itens
           where compra_id = p_compra and produto_id is not null group by produto_id order by produto_id loop
    v_ultima := not exists (select 1 from public.compras_itens o join public.compras c on c.id = o.compra_id
                            where o.produto_id = i.produto_id and c.cancelada_em is null and c.criado_em > v_data);
    update public.produtos
      set estoque = estoque - i.qtd,
          custo = case when v_ultima and custo = i.custo then coalesce(i.custo_antes, custo) else custo end,
          preco_venda = case when v_ultima and preco_venda = i.preco then coalesce(i.preco_antes, preco_venda) else preco_venda end
      where id = i.produto_id and estoque >= i.qtd;
    if not found then raise exception 'Parte de % já saiu do estoque. A compra não pode ser cancelada.', i.nome; end if;
  end loop;
  update public.financeiro set status = 'CANCELADO' where compra_id = p_compra;
end $$;

commit;

notify pgrst, 'reload schema';
