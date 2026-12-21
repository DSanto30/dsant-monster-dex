-- DSant Monster Dex — pendências do Supabase das v7.11 a v7.17, num arquivo só
-- Rode no SQL Editor do Supabase (projeto Monster Dex) uma única vez:
-- SQL Editor -> New query -> colar este arquivo inteiro -> Run.
--
-- Este arquivo substitui rodar separados:
--   supabase-migracao-classes-por-jogo.sql        (v7.11)
--   supabase-migracao-cacadores-so-logados.sql    (v7.15)
--   supabase-migracao-provas-conquistas.sql       (v7.17)
-- Se algum deles já foi rodado, rodar este também não apaga nada:
-- as criações são "se não existir" e as políticas são recriadas iguais.
--
-- Correção incluída aqui: a visão profiles_public passa a trazer também
-- weapon_classes E conquistas. Sem a coluna conquistas na visão, o
-- quadrado de conquistas apareceria vazio no perfil visto por outro
-- caçador, mesmo com a prova salva na nuvem.

-- ---------------------------------------------------------------------
-- 1) Classes por jogo (v7.11) e resumo de conquistas (v7.17)
-- ---------------------------------------------------------------------
alter table public.profiles
  add column if not exists weapon_classes jsonb not null default '{}'::jsonb;

alter table public.profiles
  drop constraint if exists profiles_weapon_classes_check;
alter table public.profiles
  add constraint profiles_weapon_classes_check check (
    jsonb_typeof(weapon_classes) = 'object'
  );

alter table public.profiles
  add column if not exists conquistas jsonb not null default '{}'::jsonb;

-- Visão do perfil que outros caçadores logados veem (sem discord).
drop view if exists public.profiles_public;
create view public.profiles_public as
  select id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
         favorite_weapon, main_weapon_class, weapon_classes, avatar_url,
         play_time, timezone, role, created_at, updated_at, conquistas
    from public.profiles
   where status <> 'banned';

-- ---------------------------------------------------------------------
-- 2) Caçadores só para quem está logado (v7.15)
-- ---------------------------------------------------------------------
revoke select on public.profiles_public from anon;
grant select on public.profiles_public to authenticated;

revoke select (id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
               favorite_weapon, play_time, timezone, role, status,
               created_at, updated_at, main_weapon_class, avatar_url,
               weapon_classes, conquistas)
  on public.profiles from anon;
drop policy if exists profiles_select_anon on public.profiles;

revoke select on public.rooms from anon;
grant select on public.rooms to authenticated;
drop policy if exists rooms_select_public on public.rooms;
drop policy if exists rooms_select_logged on public.rooms;
create policy rooms_select_logged on public.rooms
  for select to authenticated
  using (is_public or public.is_mod_or_admin());

revoke execute on function public.profile_discord(uuid) from anon;
grant execute on function public.profile_discord(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 3) Fotos de prova das conquistas/coroas (v7.17)
-- Bucket privado: dono envia/atualiza/apaga na própria pasta;
-- leitura só para caçadores logados.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('provas', 'provas', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false;

drop policy if exists provas_leitura_logados on storage.objects;
create policy provas_leitura_logados on storage.objects
  for select to authenticated
  using (bucket_id = 'provas');

drop policy if exists provas_enviar_propria_pasta on storage.objects;
create policy provas_enviar_propria_pasta on storage.objects
  for insert to authenticated
  with check (bucket_id = 'provas' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists provas_atualizar_propria_pasta on storage.objects;
create policy provas_atualizar_propria_pasta on storage.objects
  for update to authenticated
  using (bucket_id = 'provas' and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'provas' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists provas_apagar_propria_pasta on storage.objects;
create policy provas_apagar_propria_pasta on storage.objects
  for delete to authenticated
  using (bucket_id = 'provas' and (storage.foldername(name))[1] = auth.uid()::text);
