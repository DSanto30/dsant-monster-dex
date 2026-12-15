-- ============================================================================
-- DSant Monster Dex — Etapa 3 (Caçadores): migração completa do Supabase
-- ============================================================================
-- COMO USAR: painel do Supabase -> SQL Editor -> New query -> cole este arquivo
-- inteiro -> Run. Pode rodar de novo sem quebrar (idempotente): tabelas usam
-- "if not exists", políticas e gatilhos são recriados, salas usam
-- "on conflict do nothing".
--
-- O QUE ESTE ARQUIVO CRIA
--   profiles           perfil público do caçador (1 por conta do Auth)
--   profiles_public    visão pública do perfil, SEM o campo discord
--   rooms              salas de chat (geral + uma por jogo)
--   messages           mensagens das salas (apagar = soft delete)
--   blocks             bloqueios entre caçadores
--   reports            denúncias para a moderação
--   moderation_actions registro de ações de moderação (auditoria)
--   banned_words       lista de palavras bloqueadas no chat (editável)
--   dex_progress       progresso do Dex na conta (fase futura, já protegido)
--
-- SEGURANÇA (resumo): RLS ativado em todas as tabelas. O site usa só a chave
-- anon/publishable; quem manda nas permissões é o banco, não a tela.
-- A chave service_role/secret NUNCA vai para o site nem para o repositório.
-- E-mail nunca fica em tabela pública: ele vive só no auth.users.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1) TABELAS
-- ----------------------------------------------------------------------------

-- Perfil público do caçador. O id é o mesmo id da conta no Supabase Auth;
-- se a conta for excluída, o perfil (e o resto, em cascata) some junto.
create table if not exists public.profiles (
  id             uuid primary key references auth.users (id) on delete cascade,
  hunter_name    text not null
                 check (char_length(trim(hunter_name)) between 3 and 24),
  avatar_monster text check (char_length(avatar_monster) <= 60),
  bio            text check (char_length(bio) <= 280),
  -- ids de jogo iguais aos do app (DATA.games do index.html)
  games          text[] not null default '{}'
                 check (games <@ array['mh1','mhg','mhf','mh2','mhf2','mhfu',
                                        'mh3','mhp3','mh3u','mh4','mh4u','mhgen',
                                        'mhgu','mhw','mhwi','mhr','mhrs','mhwilds']),
  platforms      text[] not null default '{}'
                 check (platforms <@ array['pc','ps5','ps4','switch','xbox',
                                             'mobile','emulador']),
  hr             int check (hr between 0 and 9999),
  mr             int check (mr between 0 and 9999),
  favorite_weapon text check (favorite_weapon in
                 ('great-sword','long-sword','sword-and-shield','dual-blades',
                  'hammer','hunting-horn','lance','gunlance','switch-axe',
                  'charge-blade','insect-glaive','light-bowgun','heavy-bowgun','bow')),
  play_time      text check (play_time in
                 ('manha','tarde','noite','madrugada','variado')),
  timezone       text check (char_length(timezone) <= 64),
  -- Discord é opcional e NÃO aparece na visão pública (só para logados,
  -- pela função profile_discord mais abaixo).
  discord        text check (char_length(discord) <= 64),
  role           text not null default 'hunter'
                 check (role in ('hunter','mod','admin')),
  status         text not null default 'active'
                 check (status in ('active','muted','banned')),
  muted_until    timestamptz,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

-- Nome de caçador único sem diferenciar maiúsculas ("DSanto" = "dsanto").
create unique index if not exists profiles_hunter_name_lower_idx
  on public.profiles (lower(hunter_name));
create index if not exists profiles_games_idx     on public.profiles using gin (games);
create index if not exists profiles_platforms_idx on public.profiles using gin (platforms);
create index if not exists profiles_updated_idx   on public.profiles (updated_at desc);

-- Salas de chat. id em texto para combinar com os ids de jogo do app.
create table if not exists public.rooms (
  id                text primary key check (id ~ '^[a-z0-9_-]{2,32}$'),
  title             text not null check (char_length(title) between 2 and 80),
  game_id           text,              -- null = sala geral
  description       text check (char_length(description) <= 200),
  is_public         boolean not null default true,
  slow_mode_seconds int not null default 0 check (slow_mode_seconds between 0 and 3600),
  sort_order        int not null default 100,
  created_at        timestamptz not null default now()
);

-- Mensagens. Apagar é "soft delete": deleted_at preenchido some da tela,
-- mas fica guardado para a moderação auditar (e some de vez na retenção).
create table if not exists public.messages (
  id         bigint generated always as identity primary key,
  room_id    text not null references public.rooms (id) on delete cascade,
  author_id  uuid not null references public.profiles (id) on delete cascade,
  body       text not null check (char_length(trim(body)) between 1 and 500),
  created_at timestamptz not null default now(),
  deleted_at timestamptz,
  deleted_by uuid references public.profiles (id) on delete set null
);
create index if not exists messages_room_created_idx
  on public.messages (room_id, created_at desc);
create index if not exists messages_author_created_idx
  on public.messages (author_id, created_at desc);

-- Bloqueios: quem bloqueou deixa de ver as mensagens do bloqueado.
create table if not exists public.blocks (
  blocker_id uuid not null references public.profiles (id) on delete cascade,
  blocked_id uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

-- Denúncias: fila simples para a moderação (Yuri no começo).
create table if not exists public.reports (
  id          bigint generated always as identity primary key,
  reporter_id uuid not null references public.profiles (id) on delete cascade,
  reported_id uuid not null references public.profiles (id) on delete cascade,
  message_id  bigint references public.messages (id) on delete set null,
  reason      text not null check (reason in
              ('spam','ofensa','assedio','conteudo-improprio','outro')),
  details     text check (char_length(details) <= 500),
  status      text not null default 'open'
              check (status in ('open','reviewed','actioned','dismissed')),
  created_at  timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references public.profiles (id) on delete set null,
  check (reporter_id <> reported_id)
);
create index if not exists reports_status_created_idx
  on public.reports (status, created_at desc);

-- Registro de ações de moderação (quem fez o quê, quando, em quem).
create table if not exists public.moderation_actions (
  id         bigint generated always as identity primary key,
  actor_id   uuid not null references public.profiles (id) on delete cascade,
  target_id  uuid references public.profiles (id) on delete set null,
  action     text not null check (action in
             ('delete_message','mute','unmute','ban','unban','dismiss_report',
              'action_report','promote','demote','other')),
  details    text check (char_length(details) <= 500),
  created_at timestamptz not null default now()
);

-- Palavras bloqueadas no chat (primeira barreira anti-ofensa/spam).
-- Começa vazia: a moderação adiciona pelo painel ou pelo app depois.
-- Ninguém além de mod/admin consegue ler esta lista.
create table if not exists public.banned_words (
  word       text primary key check (char_length(word) between 2 and 60),
  created_at timestamptz not null default now()
);

-- Fase futura: progresso do Dex sincronizado na conta (JSON por usuário).
-- Já nasce com RLS só-do-dono; o app ainda não usa.
create table if not exists public.dex_progress (
  user_id    uuid primary key references public.profiles (id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- ----------------------------------------------------------------------------
-- 2) FUNÇÕES AUXILIARES (usadas pelas políticas e gatilhos)
--    security definer = rodam com permissão do dono da função, para poder
--    consultar profiles sem cair na própria política (evita recursão de RLS).
-- ----------------------------------------------------------------------------

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and role = 'admin');
$$;

create or replace function public.is_mod_or_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and role in ('mod','admin'));
$$;

-- Discord de um caçador: só quem está logado consegue ver (reduz spam/scraping).
-- Retorna null para visitante deslogado ou perfil sem Discord.
create or replace function public.profile_discord(p_profile_id uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then null
              else (select discord from public.profiles where id = p_profile_id)
         end;
$$;

-- ----------------------------------------------------------------------------
-- 3) VISÃO PÚBLICA DO PERFIL (sem discord, sem campos de moderação)
--    É esta visão que o site usa para busca de caçadores e nomes no chat.
-- ----------------------------------------------------------------------------
create or replace view public.profiles_public as
  select id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
         favorite_weapon, play_time, timezone, role, created_at, updated_at
  from public.profiles
  where status <> 'banned';

-- ----------------------------------------------------------------------------
-- 4) GATILHOS (regras que valem mesmo se alguém burlar a tela do site)
-- ----------------------------------------------------------------------------

-- updated_at automático.
create or replace function public.touch_updated_at()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists profiles_touch_updated_at on public.profiles;
create trigger profiles_touch_updated_at
  before update on public.profiles
  for each row execute function public.touch_updated_at();

drop trigger if exists dex_progress_touch_updated_at on public.dex_progress;
create trigger dex_progress_touch_updated_at
  before update on public.dex_progress
  for each row execute function public.touch_updated_at();

-- Proteção do perfil:
--  * ninguém muda o próprio role/status/muted_until (só mod/admin, e role
--    só admin muda);
--  * nomes reservados (admin, dsanto, yuri...) só para a equipe;
--  * quem roda pelo SQL Editor (auth.uid() nulo) não é barrado — é assim
--    que o Yuri vira admin na primeira vez (ver fim do arquivo).
create or replace function public.profiles_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_reserved text[] := array['admin','administrador','moderador','mod','dsanto',
                             'dsant','yuri','suporte','sistema','monsterdex',
                             'dsantmonsterdex','oficial'];
begin
  if auth.uid() is null then
    return new;  -- SQL Editor / manutenção
  end if;

  if tg_op = 'INSERT' then
    if new.role <> 'hunter' or new.status <> 'active' or new.muted_until is not null then
      raise exception 'Perfil novo sempre começa como caçador ativo.';
    end if;
    if lower(trim(new.hunter_name)) = any (v_reserved) then
      raise exception 'Este nome de caçador é reservado para a equipe.';
    end if;
  else  -- UPDATE
    new.id := old.id;
    new.created_at := old.created_at;
    if not public.is_mod_or_admin() then
      new.role := old.role;
      new.status := old.status;
      new.muted_until := old.muted_until;
      if lower(trim(new.hunter_name)) = any (v_reserved)
         and lower(trim(old.hunter_name)) <> lower(trim(new.hunter_name)) then
        raise exception 'Este nome de caçador é reservado para a equipe.';
      end if;
    elsif not public.is_admin() then
      new.role := old.role;  -- mod não promove ninguém; só admin
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_guard_trigger on public.profiles;
create trigger profiles_guard_trigger
  before insert or update on public.profiles
  for each row execute function public.profiles_guard();

-- Regras de envio de mensagem (rate limit + slow mode + anti-spam):
--  * conta silenciada/banida não posta (a política também checa);
--  * no máximo 5 mensagens em 10 segundos (conta com menos de 10 minutos
--    de perfil: no máximo 2 em 10 segundos);
--  * slow mode da sala: espera mínima entre duas mensagens na mesma sala;
--  * conta com menos de 10 minutos não posta links (anti-spam clássico);
--  * palavra da lista banned_words barra a mensagem.
create or replace function public.messages_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_profile public.profiles%rowtype;
  v_slow int;
  v_recent int;
  v_limit int;
  v_last timestamptz;
begin
  if auth.uid() is null then
    return new;  -- SQL Editor / manutenção
  end if;

  select * into v_profile from public.profiles where id = new.author_id;
  if not found then
    raise exception 'Crie seu perfil de caçador antes de usar o chat.';
  end if;
  if v_profile.status = 'banned' then
    raise exception 'Esta conta foi banida do chat.';
  end if;
  if v_profile.status = 'muted' and (v_profile.muted_until is null or v_profile.muted_until > now()) then
    raise exception 'Você está silenciado temporariamente.';
  end if;

  new.body := trim(new.body);

  if v_profile.created_at > now() - interval '10 minutes'
     and new.body ~* '(https?://|www\.)' then
    raise exception 'Contas novas não podem postar links nos primeiros 10 minutos.';
  end if;

  if exists (select 1 from public.banned_words bw
             where position(lower(bw.word) in lower(new.body)) > 0) then
    raise exception 'Mensagem bloqueada pelo filtro da comunidade.';
  end if;

  select slow_mode_seconds into v_slow from public.rooms where id = new.room_id;
  if coalesce(v_slow, 0) > 0 and v_profile.role = 'hunter' then
    select max(created_at) into v_last from public.messages
     where room_id = new.room_id and author_id = new.author_id;
    if v_last is not null and v_last > now() - make_interval(secs => v_slow) then
      raise exception 'Modo lento nesta sala: aguarde % segundos entre mensagens.', v_slow;
    end if;
  end if;

  v_limit := case when v_profile.created_at > now() - interval '10 minutes'
                  then 2 else 5 end;
  select count(*) into v_recent from public.messages
   where author_id = new.author_id
     and created_at > now() - interval '10 seconds';
  if v_recent >= v_limit then
    raise exception 'Você está enviando mensagens rápido demais. Aguarde alguns segundos.';
  end if;

  return new;
end;
$$;

drop trigger if exists messages_guard_trigger on public.messages;
create trigger messages_guard_trigger
  before insert on public.messages
  for each row execute function public.messages_guard();

-- Mensagem não se edita: o único UPDATE permitido é o soft delete
-- (preencher deleted_at/deleted_by). Vale para autor e moderação.
create or replace function public.messages_no_edit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  new.id := old.id;
  new.room_id := old.room_id;
  new.author_id := old.author_id;
  new.body := old.body;
  new.created_at := old.created_at;
  if old.deleted_at is not null then
    new.deleted_at := old.deleted_at;  -- já apagada: não "desapaga"
    new.deleted_by := old.deleted_by;
  elsif new.deleted_at is not null and new.deleted_by is null then
    new.deleted_by := auth.uid();
  end if;
  return new;
end;
$$;

drop trigger if exists messages_no_edit_trigger on public.messages;
create trigger messages_no_edit_trigger
  before update on public.messages
  for each row execute function public.messages_no_edit();

-- Denúncia precisa apontar para mensagem do denunciado (quando há mensagem)
-- e o mesmo caçador não denuncia a mesma mensagem duas vezes.
create or replace function public.reports_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  if new.message_id is not null and not exists (
       select 1 from public.messages
        where id = new.message_id and author_id = new.reported_id) then
    raise exception 'A mensagem denunciada não pertence a este caçador.';
  end if;
  if new.message_id is not null and exists (
       select 1 from public.reports
        where reporter_id = new.reporter_id and message_id = new.message_id
          and status = 'open') then
    raise exception 'Você já denunciou esta mensagem. A moderação vai olhar.';
  end if;
  return new;
end;
$$;

drop trigger if exists reports_guard_trigger on public.reports;
create trigger reports_guard_trigger
  before insert on public.reports
  for each row execute function public.reports_guard();

-- ----------------------------------------------------------------------------
-- 5) RLS + PERMISSÕES (quem pode ler/escrever o quê)
-- ----------------------------------------------------------------------------
alter table public.profiles           enable row level security;
alter table public.rooms              enable row level security;
alter table public.messages           enable row level security;
alter table public.blocks             enable row level security;
alter table public.reports            enable row level security;
alter table public.moderation_actions enable row level security;
alter table public.banned_words       enable row level security;
alter table public.dex_progress       enable row level security;

-- Permissões de tabela (o RLS filtra as linhas; sem GRANT nem a política vale).
-- profiles: visitante lê só colunas públicas; logado lê a própria linha
-- inteira (inclui o próprio discord) — perfis alheios vêm de profiles_public.
revoke all on public.profiles from anon, authenticated;
grant select (id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
              favorite_weapon, play_time, timezone, role, status,
              created_at, updated_at)
  on public.profiles to anon;
grant select, insert, update, delete on public.profiles to authenticated;
grant select on public.profiles_public to anon, authenticated;

revoke all on public.rooms from anon, authenticated;
grant select on public.rooms to anon, authenticated;
grant insert, update, delete on public.rooms to authenticated;  -- RLS: só admin

revoke all on public.messages from anon, authenticated;
grant select, insert, update on public.messages to authenticated;  -- sem delete

revoke all on public.blocks from anon, authenticated;
grant select, insert, delete on public.blocks to authenticated;

revoke all on public.reports from anon, authenticated;
grant select, insert, update on public.reports to authenticated;

revoke all on public.moderation_actions from anon, authenticated;
grant select, insert on public.moderation_actions to authenticated;  -- RLS: só mod/admin

revoke all on public.banned_words from anon, authenticated;
grant select, insert, update, delete on public.banned_words to authenticated;  -- RLS: só mod/admin

revoke all on public.dex_progress from anon, authenticated;
grant select, insert, update, delete on public.dex_progress to authenticated;

grant execute on function public.profile_discord(uuid) to anon, authenticated;
grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public.is_mod_or_admin() to anon, authenticated;

-- --- profiles ---------------------------------------------------------------
drop policy if exists profiles_select_anon on public.profiles;
create policy profiles_select_anon on public.profiles
  for select to anon using (status <> 'banned');

drop policy if exists profiles_select_own_or_mod on public.profiles;
create policy profiles_select_own_or_mod on public.profiles
  for select to authenticated
  using (id = auth.uid() or public.is_mod_or_admin());

drop policy if exists profiles_insert_own on public.profiles;
create policy profiles_insert_own on public.profiles
  for insert to authenticated
  with check (id = auth.uid() and role = 'hunter' and status = 'active');

drop policy if exists profiles_update_own_or_mod on public.profiles;
create policy profiles_update_own_or_mod on public.profiles
  for update to authenticated
  using (id = auth.uid() or public.is_mod_or_admin())
  with check (id = auth.uid() or public.is_mod_or_admin());

drop policy if exists profiles_delete_own on public.profiles;
create policy profiles_delete_own on public.profiles
  for delete to authenticated using (id = auth.uid());

-- --- rooms ------------------------------------------------------------------
drop policy if exists rooms_select_public on public.rooms;
create policy rooms_select_public on public.rooms
  for select to anon, authenticated
  using (is_public or public.is_mod_or_admin());

drop policy if exists rooms_write_admin on public.rooms;
create policy rooms_write_admin on public.rooms
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- --- messages ---------------------------------------------------------------
-- Leitura: só logado, sem mensagem apagada e sem autor bloqueado por você.
drop policy if exists messages_select_logged on public.messages;
create policy messages_select_logged on public.messages
  for select to authenticated
  using (
    (deleted_at is null or public.is_mod_or_admin())  -- mod audita apagadas
    and not exists (select 1 from public.blocks b
                    where b.blocker_id = auth.uid()
                      and b.blocked_id = messages.author_id)
  );

-- Envio: logado, com perfil ativo (não silenciado/banido), em sala pública.
-- Rate limit e slow mode ficam no gatilho messages_guard.
drop policy if exists messages_insert_active on public.messages;
create policy messages_insert_active on public.messages
  for insert to authenticated
  with check (
    author_id = auth.uid()
    and exists (select 1 from public.profiles p
                where p.id = auth.uid()
                  and p.status <> 'banned'
                  and (p.status = 'active'
                       or (p.status = 'muted' and p.muted_until is not null
                           and p.muted_until <= now())))
    and exists (select 1 from public.rooms r
                where r.id = room_id and r.is_public)
  );

-- Apagar (soft delete): autor da mensagem ou moderação.
drop policy if exists messages_soft_delete on public.messages;
create policy messages_soft_delete on public.messages
  for update to authenticated
  using (author_id = auth.uid() or public.is_mod_or_admin())
  with check (author_id = auth.uid() or public.is_mod_or_admin());

-- --- blocks -----------------------------------------------------------------
drop policy if exists blocks_own on public.blocks;
create policy blocks_own on public.blocks
  for all to authenticated
  using (blocker_id = auth.uid())
  with check (blocker_id = auth.uid());

-- --- reports ----------------------------------------------------------------
drop policy if exists reports_select_own_or_mod on public.reports;
create policy reports_select_own_or_mod on public.reports
  for select to authenticated
  using (reporter_id = auth.uid() or public.is_mod_or_admin());

drop policy if exists reports_insert_own on public.reports;
create policy reports_insert_own on public.reports
  for insert to authenticated
  with check (reporter_id = auth.uid() and status = 'open');

drop policy if exists reports_update_mod on public.reports;
create policy reports_update_mod on public.reports
  for update to authenticated
  using (public.is_mod_or_admin())
  with check (public.is_mod_or_admin());

-- --- moderation_actions / banned_words --------------------------------------
drop policy if exists moderation_actions_mod on public.moderation_actions;
create policy moderation_actions_mod on public.moderation_actions
  for all to authenticated
  using (public.is_mod_or_admin())
  with check (public.is_mod_or_admin() and actor_id = auth.uid());

drop policy if exists banned_words_mod on public.banned_words;
create policy banned_words_mod on public.banned_words
  for all to authenticated
  using (public.is_mod_or_admin())
  with check (public.is_mod_or_admin());

-- --- dex_progress (fase futura): só o dono, em tudo --------------------------
drop policy if exists dex_progress_own on public.dex_progress;
create policy dex_progress_own on public.dex_progress
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- ----------------------------------------------------------------------------
-- 6) SALAS PADRÃO (geral + uma por jogo principal/expansão do Dex)
--    Rodar de novo não duplica nem apaga ajustes feitos no painel.
-- ----------------------------------------------------------------------------
insert into public.rooms (id, title, game_id, description, sort_order) values
  ('geral',    'Geral',                              null,      'Conversa geral da guilda: dúvidas, achados e combinações de caçada.', 0),
  ('mhwilds',  'Monster Hunter Wilds',               'mhwilds', 'Caçadas e dúvidas do Wilds.', 10),
  ('mhrs',     'Monster Hunter Rise: Sunbreak',      'mhrs',    'Caçadas e dúvidas do Sunbreak.', 11),
  ('mhr',      'Monster Hunter Rise',                'mhr',     'Caçadas e dúvidas do Rise.', 12),
  ('mhwi',     'Monster Hunter World: Iceborne',     'mhwi',    'Caçadas e dúvidas do Iceborne.', 13),
  ('mhw',      'Monster Hunter: World',              'mhw',     'Caçadas e dúvidas do World.', 14),
  ('mhgu',     'Monster Hunter Generations Ultimate','mhgu',    'Caçadas e dúvidas do MHGU.', 15),
  ('mhgen',    'Monster Hunter Generations',         'mhgen',   'Caçadas e dúvidas do Generations.', 16),
  ('mh4u',     'Monster Hunter 4 Ultimate',          'mh4u',    'Caçadas e dúvidas do MH4U.', 17),
  ('mh4',      'Monster Hunter 4',                   'mh4',     'Caçadas e dúvidas do MH4.', 18),
  ('mh3u',     'Monster Hunter 3 Ultimate',          'mh3u',    'Caçadas e dúvidas do MH3U.', 19),
  ('mhp3',     'Monster Hunter Portable 3rd',        'mhp3',    'Caçadas e dúvidas do MHP3rd.', 20),
  ('mh3',      'Monster Hunter Tri',                 'mh3',     'Caçadas e dúvidas do Tri.', 21),
  ('mhfu',     'Monster Hunter Freedom Unite',       'mhfu',    'Caçadas e dúvidas do MHFU.', 22),
  ('mhf2',     'Monster Hunter Freedom 2',           'mhf2',    'Caçadas e dúvidas do MHF2.', 23),
  ('mh2',      'Monster Hunter 2 (Dos)',             'mh2',     'Caçadas e dúvidas do MH2.', 24),
  ('mhf',      'Monster Hunter Freedom',             'mhf',     'Caçadas e dúvidas do MHF1.', 25),
  ('mhg',      'Monster Hunter G',                   'mhg',     'Caçadas e dúvidas do MHG.', 26),
  ('mh1',      'Monster Hunter',                     'mh1',     'Caçadas e dúvidas do primeiro Monster Hunter.', 27)
on conflict (id) do nothing;

-- ----------------------------------------------------------------------------
-- 7) REALTIME: mensagens novas chegam na tela sem recarregar (respeita o RLS).
-- ----------------------------------------------------------------------------
alter table public.messages replica identity full;

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                     where pubname = 'supabase_realtime'
                       and schemaname = 'public' and tablename = 'messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 8) RETENÇÃO: apaga mensagens com mais de 90 dias e denúncias resolvidas
--    com mais de 180 dias (mantém o banco enxuto no plano gratuito).
--    Tenta agendar todo dia às 04:00 UTC via pg_cron; se a extensão não
--    estiver disponível, a função continua existindo para rodar na mão:
--      select public.cleanup_old_data();
-- ----------------------------------------------------------------------------
create or replace function public.cleanup_old_data()
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.messages where created_at < now() - interval '90 days';
  delete from public.reports
   where status in ('reviewed','actioned','dismissed')
     and created_at < now() - interval '180 days';
end;
$$;

revoke execute on function public.cleanup_old_data() from anon, authenticated;

-- Excluir a própria conta (LGPD): apaga o usuário do Auth e, em cascata,
-- perfil, mensagens, bloqueios, denúncias e progresso. Só apaga a si mesmo.
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'Você precisa estar logado para excluir a conta.';
  end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke execute on function public.delete_my_account() from anon;
grant execute on function public.delete_my_account() to authenticated;

do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then
    raise notice 'pg_cron indisponível (%). Rode select public.cleanup_old_data(); manualmente de vez em quando.', sqlerrm;
    return;
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('dsant-cleanup-old-data')
      where exists (select 1 from cron.job where jobname = 'dsant-cleanup-old-data');
    perform cron.schedule('dsant-cleanup-old-data', '0 4 * * *',
                          'select public.cleanup_old_data();');
  end if;
exception when others then
  raise notice 'Não consegui agendar a limpeza automática (%). A função cleanup_old_data continua disponível.', sqlerrm;
end;
$$;

-- ============================================================================
-- 9) DEPOIS DE SE CADASTRAR NO APP: virar admin (rodar UMA vez, trocando o
--    e-mail pelo seu). Também libera o nome reservado "DSanto" para você.
--    Descomente as duas linhas abaixo, ajuste e rode no SQL Editor.
-- ============================================================================
-- update public.profiles set role = 'admin'
--  where id = (select id from auth.users where email = 'SEU-EMAIL-AQUI');
-- update public.profiles set hunter_name = 'DSanto'
--  where id = (select id from auth.users where email = 'SEU-EMAIL-AQUI');
