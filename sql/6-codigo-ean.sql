-- PASSO 6: código EAN/GTIN dos produtos (opcional e sem repetição).
-- Acrescenta uma coluna; nenhum produto existente é alterado.
-- Pode ser rodado de novo sem problema.

begin;

alter table public.produtos
  add column if not exists ean text
  constraint produtos_ean_check check (ean ~ '^([0-9]{8}|[0-9]{12,14})$');
create unique index if not exists produtos_ean_unico on public.produtos (ean);

commit;

notify pgrst, 'reload schema';
