-- PASSO 2: dá um perfil a uma pessoa. Rode uma vez para cada uma.
-- Antes, crie o acesso dela em: Authentication > Users > Add user.
-- Troque os três valores abaixo. Perfil: 'Administrador' ou 'Empregado'.
-- Deve aparecer uma linha no resultado. Se vier vazio, o e-mail não confere.

insert into public.perfis (id, nome, perfil)
select id, 'Nome da pessoa', 'Administrador'
from auth.users
where email = lower('email@exemplo.com')
on conflict (id) do update set nome = excluded.nome, perfil = excluded.perfil
returning nome, perfil;
