-- DSant Monster Dex — classe por jogo no perfil do caçador (v7.11)
-- Rode no SQL Editor do Supabase (projeto Monster Dex) uma única vez.
-- Adiciona profiles.weapon_classes (jsonb: {"mhf":"hammer","mhfu":"sword-and-shield"})
-- e atualiza a visão pública. Quem já tem classe única (main_weapon_class)
-- não perde nada: ela continua como emblema padrão.

alter table public.profiles
  add column if not exists weapon_classes jsonb not null default '{}'::jsonb;

-- O app valida chaves (jogos) e valores (classes); aqui só o formato.
alter table public.profiles
  drop constraint if exists profiles_weapon_classes_check;
alter table public.profiles
  add constraint profiles_weapon_classes_check check (
    jsonb_typeof(weapon_classes) = 'object'
  );

drop view if exists public.profiles_public;
create view public.profiles_public as
  select id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
         favorite_weapon, main_weapon_class, weapon_classes, avatar_url,
         play_time, timezone, role, created_at, updated_at
    from public.profiles
   where status <> 'banned';

grant select on public.profiles_public to authenticated; -- só logados (v7.15)
