-- PASSO 5: forma de pagamento, fiado e cancelamento.
-- Acrescenta colunas e funções; nenhum registro existente é alterado.
-- Rode depois do passo 4. Pode ser rodado de novo sem problema.

begin;

alter table public.vendas
  add column if not exists forma_pagamento text check (forma_pagamento in ('PIX', 'DINHEIRO', 'CARTAO', 'FIADO')),
  add column if not exists vencimento date,
  add column if not exists cancelada_em timestamptz,
  add column if not exists cancelada_por uuid;
alter table public.compras
  add column if not exists cancelada_em timestamptz,
  add column if not exists cancelada_por uuid;
alter table public.financeiro
  add column if not exists venda_id uuid references public.vendas (id);
create index if not exists financeiro_venda_idx on public.financeiro (venda_id);

alter table public.financeiro drop constraint if exists financeiro_status_check;
alter table public.financeiro add constraint financeiro_status_check
  check (status in ('PENDENTE', 'PAGO', 'CANCELADO'));

-- Vendas passam a ser gravadas só por esta função. Ela roda com permissão própria
-- porque o empregado cria a conta do fiado sem ter acesso ao financeiro.
drop function if exists public.registrar_venda(uuid, numeric, numeric, jsonb);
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

  insert into public.vendas (id, cliente_id, desconto, total, forma_pagamento, vencimento)
    values (v_id, p_cliente, p_desconto, p_total, p_forma, case when p_forma = 'FIADO' then p_vencimento end);
  insert into public.vendas_itens (venda_id, produto_id, produto_nome, quantidade, preco_unitario)
    select v_id, x.id, x.nome, x.qtd, x.preco from jsonb_to_recordset(v_itens) as x(id uuid, nome text, qtd integer, preco numeric);
  if p_forma = 'FIADO' and p_total > 0 then
    insert into public.financeiro (tipo, descricao, valor, vencimento, status, cliente_id, venda_id)
      values ('RECEBER', 'Fiado: ' || v_cliente, p_total, p_vencimento, 'PENDENTE', p_cliente, v_id);
  end if;
  return v_id;
end $$;

-- Só administradores cancelam. O registro continua no histórico.
create or replace function public.cancelar_venda(p_venda uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not privado.e_admin() then raise exception 'Só um administrador pode cancelar vendas.'; end if;
  update public.vendas set cancelada_em = now(), cancelada_por = auth.uid()
    where id = p_venda and cancelada_em is null;
  if not found then raise exception 'Esta venda já foi cancelada ou não existe.'; end if;
  update public.produtos p set estoque = coalesce(p.estoque, 0) + x.qtd
    from (select produto_id, sum(quantidade)::integer as qtd from public.vendas_itens
          where venda_id = p_venda group by produto_id) x
    where p.id = x.produto_id;
  update public.financeiro set status = 'CANCELADO' where venda_id = p_venda;
end $$;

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
end $$;

revoke insert on public.vendas, public.vendas_itens from authenticated;
revoke all on function public.registrar_venda(uuid, numeric, numeric, text, date, jsonb),
  public.cancelar_venda(uuid), public.cancelar_compra(uuid) from public, anon;
grant execute on function public.registrar_venda(uuid, numeric, numeric, text, date, jsonb),
  public.cancelar_venda(uuid), public.cancelar_compra(uuid) to authenticated;

commit;

notify pgrst, 'reload schema';
