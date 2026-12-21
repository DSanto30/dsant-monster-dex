-- DSant Monster Dex — Caçadores só para quem está logado (v7.15)
-- Rode no SQL Editor do Supabase (projeto Monster Dex) uma única vez.
--
-- Pedido do Yuri (20/12/2026): quem não fez login não pode buscar nem ver
-- caçadores; sem conta, a aba Caçadores mostra só a tela de entrar.
-- O app (v7.15) já esconde busca/lista/perfis/salas deslogado e não faz
-- essas consultas sem sessão. Esta migração fecha a porta no BANCO também:
-- hoje o papel anon (visitante sem login) ainda tem SELECT em
-- profiles_public, nas colunas públicas de profiles e em rooms, então
-- quem chamasse a API direto, fora do site, ainda leria perfis e salas.
-- Depois dela, só authenticated (logado) lê essas tabelas/visão.
--
-- Não mexe em dados, não apaga nada e não afeta quem está logado.
-- profile_discord já devolve null para anon; aqui também revogamos a
-- execução para anon. is_admin/is_mod_or_admin continuam como estão
-- (são usadas dentro das políticas RLS).

-- Visão pública do perfil: só logados.
revoke select on public.profiles_public from anon;
grant select on public.profiles_public to authenticated;

-- Colunas públicas da tabela profiles: só logados (a própria linha inteira
-- e a moderação já eram só de authenticated).
revoke select (id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
               favorite_weapon, play_time, timezone, role, status,
               created_at, updated_at, main_weapon_class, avatar_url)
  on public.profiles from anon;
drop policy if exists profiles_select_anon on public.profiles;

-- Salas de chat: lista só para logados.
revoke select on public.rooms from anon;
grant select on public.rooms to authenticated;
drop policy if exists rooms_select_public on public.rooms;
drop policy if exists rooms_select_logged on public.rooms;
create policy rooms_select_logged on public.rooms
  for select to authenticated
  using (is_public or public.is_mod_or_admin());

-- Discord de outro caçador: só logados podem pedir.
revoke execute on function public.profile_discord(uuid) from anon;
grant execute on function public.profile_discord(uuid) to authenticated;
