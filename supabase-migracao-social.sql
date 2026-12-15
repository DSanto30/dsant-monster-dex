-- ============================================================================
-- DSant Monster Dex — Pacote social: amigos, chat privado, grupos privados,
-- emblema da classe e foto de perfil
-- ============================================================================
-- COMO USAR: painel do Supabase -> SQL Editor -> New query -> cole este
-- arquivo inteiro -> Run. Rode DEPOIS da migração principal
-- (supabase-migracao.sql), que cria profiles/blocks/reports e as funções
-- is_admin()/is_mod_or_admin(). Pode rodar de novo sem quebrar (idempotente).
--
-- O QUE ESTE ARQUIVO CRIA/ALTERA
--   profiles.main_weapon_class  classe principal (emblema ao lado do nome)
--   profiles.avatar_url         foto de perfil (URL pública do Storage)
--   profiles_public             visão pública atualizada (classe + foto)
--   friendships                 pedidos/amizades/bloqueios entre caçadores
--   dm_conversations/dm_messages conversa privada 1 a 1 (só entre amigos)
--   private_groups/group_members/group_messages  grupos privados
--   bucket de Storage 'avatars' foto de perfil (leitura pública,
--                               escrita só do dono na própria pasta)
--
-- SEGURANÇA (resumo): RLS em todas as tabelas novas. O site usa só a chave
-- publishable; quem manda é o banco. Chat privado só existe entre amigos
-- aceitos e sem bloqueio; grupo só é visível para membros ativos.
-- A chave service_role/secret NUNCA vai para o site.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1) PERFIL: classe principal + foto
-- ----------------------------------------------------------------------------
alter table public.profiles
  add column if not exists main_weapon_class text
  check (main_weapon_class in
    ('great-sword','long-sword','sword-and-shield','dual-blades','hammer',
     'hunting-horn','lance','gunlance','switch-axe','charge-blade',
     'insect-glaive','light-bowgun','heavy-bowgun','bow'));
alter table public.profiles
  add column if not exists avatar_url text
  check (char_length(avatar_url) <= 500);

-- Quem já tinha arma favorita ganha a classe principal igual (uma vez só).
update public.profiles
   set main_weapon_class = favorite_weapon
 where main_weapon_class is null and favorite_weapon is not null;

-- Visão pública atualizada (sem discord, sem campos de moderação).
-- (drop + create porque replace não aceita coluna nova no meio da visão)
drop view if exists public.profiles_public;
create view public.profiles_public as
  select id, hunter_name, avatar_monster, bio, games, platforms, hr, mr,
         favorite_weapon, main_weapon_class, avatar_url, play_time, timezone,
         role, created_at, updated_at
  from public.profiles
  where status <> 'banned';

-- Visitante lê também as colunas novas (são públicas por desenho).
grant select (main_weapon_class, avatar_url) on public.profiles to anon;
grant select on public.profiles_public to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 2) AMIZADES
--    Uma linha por par (requester -> addressee). O índice único por par
--    ordenado impede pedido duplicado nos dois sentidos.
--    status: pending (pedido), accepted (amigos), declined (recusado),
--            blocked (bloqueado por quem fez a ação).
-- ----------------------------------------------------------------------------
create table if not exists public.friendships (
  id           bigint generated always as identity primary key,
  requester_id uuid not null references public.profiles (id) on delete cascade,
  addressee_id uuid not null references public.profiles (id) on delete cascade,
  status       text not null default 'pending'
               check (status in ('pending','accepted','declined','blocked')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (requester_id <> addressee_id)
);
create unique index if not exists friendships_par_unico_idx
  on public.friendships (least(requester_id, addressee_id),
                         greatest(requester_id, addressee_id));
create index if not exists friendships_requester_idx
  on public.friendships (requester_id, status);
create index if not exists friendships_addressee_idx
  on public.friendships (addressee_id, status);

drop trigger if exists friendships_touch_updated_at on public.friendships;
create trigger friendships_touch_updated_at
  before update on public.friendships
  for each row execute function public.touch_updated_at();

-- São amigos aceitos? (usado no chat privado e nos convites de grupo)
create or replace function public.are_friends(p_a uuid, p_b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.friendships f
     where f.status = 'accepted'
       and ((f.requester_id = p_a and f.addressee_id = p_b)
         or (f.requester_id = p_b and f.addressee_id = p_a)));
$$;

-- Há bloqueio em algum sentido? (tabela blocks ou amizade blocked)
create or replace function public.has_block(p_a uuid, p_b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.blocks b
                  where (b.blocker_id = p_a and b.blocked_id = p_b)
                     or (b.blocker_id = p_b and b.blocked_id = p_a))
      or exists (select 1 from public.friendships f
                  where f.status = 'blocked'
                    and ((f.requester_id = p_a and f.addressee_id = p_b)
                      or (f.requester_id = p_b and f.addressee_id = p_a)));
$$;

-- Regras da amizade que valem mesmo burando a tela:
--  * pedido novo nasce pending (ou blocked, ao bloquear quem não é amigo);
--  * só o destinatário aceita/recusa um pedido pending;
--  * qualquer um dos dois pode desfazer (accepted -> declined) ou bloquear;
--  * bloqueado não volta a pedir amizade para quem bloqueou.
create or replace function public.friendships_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return new;  -- SQL Editor / manutenção
  end if;

  if tg_op = 'INSERT' then
    if new.requester_id <> auth.uid() then
      raise exception 'Você só pode enviar pedido de amizade por você mesmo.';
    end if;
    if new.status not in ('pending','blocked') then
      raise exception 'Pedido de amizade novo começa como pendente.';
    end if;
    if exists (select 1 from public.blocks b
                where b.blocker_id = new.addressee_id
                  and b.blocked_id = auth.uid()) then
      raise exception 'Não foi possível enviar o pedido para este caçador.';
    end if;
    return new;
  end if;

  -- UPDATE: o par não muda.
  new.id := old.id;
  new.requester_id := old.requester_id;
  new.addressee_id := old.addressee_id;
  new.created_at := old.created_at;

  if auth.uid() not in (old.requester_id, old.addressee_id) then
    raise exception 'Esta amizade não é sua.';
  end if;

  if old.status = 'pending' and new.status in ('accepted','declined') then
    if auth.uid() <> old.addressee_id then
      raise exception 'Só quem recebeu o pedido pode aceitar ou recusar.';
    end if;
  elsif new.status = 'blocked' then
    null;  -- qualquer um dos dois pode bloquear
  elsif old.status = 'accepted' and new.status = 'declined' then
    null;  -- desfazer amizade
  elsif old.status in ('declined','blocked') and new.status = 'pending' then
    -- Novo pedido depois de recusado/desbloqueado: só quem tinha pedido
    -- (requester) tenta de novo; se estava blocked, só quem bloqueou
    -- (o requester da linha blocked) pode reabrir.
    if auth.uid() <> old.requester_id then
      raise exception 'Não foi possível enviar o pedido para este caçador.';
    end if;
  elsif new.status = old.status then
    null;
  else
    raise exception 'Mudança de amizade não permitida.';
  end if;
  return new;
end;
$$;

drop trigger if exists friendships_guard_trigger on public.friendships;
create trigger friendships_guard_trigger
  before insert or update on public.friendships
  for each row execute function public.friendships_guard();

-- ----------------------------------------------------------------------------
-- 3) CHAT PRIVADO 1 A 1 (só entre amigos aceitos, sem bloqueio)
-- ----------------------------------------------------------------------------
create table if not exists public.dm_conversations (
  id         bigint generated always as identity primary key,
  user_a     uuid not null references public.profiles (id) on delete cascade,
  user_b     uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (user_a < user_b)  -- par sempre ordenado: 1 conversa por dupla
);
create unique index if not exists dm_conversations_par_unico_idx
  on public.dm_conversations (user_a, user_b);
create index if not exists dm_conversations_a_idx
  on public.dm_conversations (user_a, updated_at desc);
create index if not exists dm_conversations_b_idx
  on public.dm_conversations (user_b, updated_at desc);

create table if not exists public.dm_messages (
  id              bigint generated always as identity primary key,
  conversation_id bigint not null references public.dm_conversations (id)
                  on delete cascade,
  author_id       uuid not null references public.profiles (id) on delete cascade,
  body            text not null check (char_length(trim(body)) between 1 and 500),
  created_at      timestamptz not null default now(),
  deleted_at      timestamptz,
  deleted_by      uuid references public.profiles (id) on delete set null
);
create index if not exists dm_messages_conv_created_idx
  on public.dm_messages (conversation_id, created_at desc);
create index if not exists dm_messages_author_created_idx
  on public.dm_messages (author_id, created_at desc);

-- Abrir (ou criar) a conversa com um amigo. Security definer porque a
-- criação precisa conferir amizade/bloqueio dos dois lados.
create or replace function public.get_or_create_dm(p_other uuid)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := auth.uid();
  v_id bigint;
begin
  if v_me is null then
    raise exception 'Você precisa estar logado.';
  end if;
  if p_other is null or p_other = v_me then
    raise exception 'Conversa privada é com outro caçador.';
  end if;
  if not public.are_friends(v_me, p_other) then
    raise exception 'Chat privado é só entre amigos. Envie um pedido de amizade primeiro.';
  end if;
  if public.has_block(v_me, p_other) then
    raise exception 'Não foi possível abrir a conversa com este caçador.';
  end if;
  insert into public.dm_conversations (user_a, user_b)
  values (least(v_me, p_other), greatest(v_me, p_other))
  on conflict (user_a, user_b) do nothing;
  select id into v_id from public.dm_conversations
   where user_a = least(v_me, p_other) and user_b = greatest(v_me, p_other);
  return v_id;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4) GRUPOS PRIVADOS
-- ----------------------------------------------------------------------------
create table if not exists public.private_groups (
  id          bigint generated always as identity primary key,
  owner_id    uuid not null references public.profiles (id) on delete cascade,
  name        text not null check (char_length(trim(name)) between 2 and 60),
  description text check (char_length(description) <= 200),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists private_groups_owner_idx
  on public.private_groups (owner_id, updated_at desc);

create table if not exists public.group_members (
  group_id   bigint not null references public.private_groups (id) on delete cascade,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  role       text not null default 'member' check (role in ('owner','member')),
  status     text not null default 'invited'
             check (status in ('invited','active')),
  invited_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index if not exists group_members_user_idx
  on public.group_members (user_id, status);

create table if not exists public.group_messages (
  id         bigint generated always as identity primary key,
  group_id   bigint not null references public.private_groups (id) on delete cascade,
  author_id  uuid not null references public.profiles (id) on delete cascade,
  body       text not null check (char_length(trim(body)) between 1 and 500),
  created_at timestamptz not null default now(),
  deleted_at timestamptz,
  deleted_by uuid references public.profiles (id) on delete set null
);
create index if not exists group_messages_group_created_idx
  on public.group_messages (group_id, created_at desc);
create index if not exists group_messages_author_created_idx
  on public.group_messages (author_id, created_at desc);

drop trigger if exists private_groups_touch_updated_at on public.private_groups;
create trigger private_groups_touch_updated_at
  before update on public.private_groups
  for each row execute function public.touch_updated_at();
drop trigger if exists group_members_touch_updated_at on public.group_members;
create trigger group_members_touch_updated_at
  before update on public.group_members
  for each row execute function public.touch_updated_at();
drop trigger if exists dm_conversations_touch_updated_at on public.dm_conversations;
create trigger dm_conversations_touch_updated_at
  before update on public.dm_conversations
  for each row execute function public.touch_updated_at();

-- É membro ativo do grupo? (base das políticas de grupo)
create or replace function public.is_group_member(p_group bigint, p_user uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.group_members gm
                  where gm.group_id = p_group and gm.user_id = p_user
                    and gm.status = 'active');
$$;

create or replace function public.is_group_owner(p_group bigint, p_user uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.private_groups g
                  where g.id = p_group and g.owner_id = p_user);
$$;

-- Criar grupo já entrando como dono (transação única).
create or replace function public.create_private_group(p_name text, p_description text)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := auth.uid();
  v_id bigint;
  v_count int;
begin
  if v_me is null then
    raise exception 'Você precisa estar logado.';
  end if;
  if not exists (select 1 from public.profiles where id = v_me and status <> 'banned') then
    raise exception 'Crie seu perfil de caçador antes de criar grupo.';
  end if;
  select count(*) into v_count from public.private_groups where owner_id = v_me;
  if v_count >= 20 then
    raise exception 'Limite de 20 grupos criados por caçador.';
  end if;
  insert into public.private_groups (owner_id, name, description)
  values (v_me, trim(p_name), nullif(trim(coalesce(p_description, '')), ''))
  returning id into v_id;
  insert into public.group_members (group_id, user_id, role, status, invited_by)
  values (v_id, v_me, 'owner', 'active', v_me);
  return v_id;
end;
$$;

-- Convidar amigo para o grupo (só dono convida; só amigo aceito entra).
create or replace function public.invite_to_group(p_group bigint, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := auth.uid();
begin
  if v_me is null then
    raise exception 'Você precisa estar logado.';
  end if;
  if not public.is_group_owner(p_group, v_me) then
    raise exception 'Só o dono do grupo pode convidar.';
  end if;
  if p_user = v_me then
    raise exception 'Você já está no grupo.';
  end if;
  if not public.are_friends(v_me, p_user) then
    raise exception 'Só dá para convidar amigos. Envie um pedido de amizade primeiro.';
  end if;
  if public.has_block(v_me, p_user) then
    raise exception 'Não foi possível convidar este caçador.';
  end if;
  insert into public.group_members (group_id, user_id, role, status, invited_by)
  values (p_group, p_user, 'member', 'invited', v_me)
  on conflict (group_id, user_id) do nothing;
end;
$$;


-- Membro não muda de grupo nem vira dono por UPDATE; a linha do dono só
-- some junto com o grupo (cascata) ou com a conta.
create or replace function public.group_members_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return coalesce(new, old);
  end if;
  if tg_op = 'UPDATE' then
    new.group_id := old.group_id;
    new.user_id := old.user_id;
    new.role := old.role;
    new.invited_by := old.invited_by;
    new.created_at := old.created_at;
    return new;
  end if;
  -- DELETE
  if old.role = 'owner'
     and exists (select 1 from public.private_groups g where g.id = old.group_id)
     and exists (select 1 from public.profiles p where p.id = old.user_id) then
    raise exception 'O dono não sai do próprio grupo: apague o grupo se quiser encerrar.';
  end if;
  return old;
end;
$$;

drop trigger if exists group_members_guard_trigger on public.group_members;
create trigger group_members_guard_trigger
  before update or delete on public.group_members
  for each row execute function public.group_members_guard();

-- ----------------------------------------------------------------------------
-- 5) GATILHO DE MENSAGENS PRIVADAS/GRUPO (mesmo espírito das salas:
--    conta ativa, filtro de palavras, anti-link de conta nova, rate limit)
-- ----------------------------------------------------------------------------
create or replace function public.private_messages_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_profile public.profiles%rowtype;
  v_recent int;
  v_limit int;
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

  v_limit := case when v_profile.created_at > now() - interval '10 minutes'
                  then 2 else 5 end;
  select count(*) into v_recent from (
    select created_at from public.dm_messages
     where author_id = new.author_id and created_at > now() - interval '10 seconds'
    union all
    select created_at from public.group_messages
     where author_id = new.author_id and created_at > now() - interval '10 seconds'
  ) recentes;
  if v_recent >= v_limit then
    raise exception 'Você está enviando mensagens rápido demais. Aguarde alguns segundos.';
  end if;

  -- Atualiza o "última atividade" da conversa/grupo.
  if tg_table_name = 'dm_messages' then
    update public.dm_conversations set updated_at = now() where id = new.conversation_id;
  elsif tg_table_name = 'group_messages' then
    update public.private_groups set updated_at = now() where id = new.group_id;
  end if;

  return new;
end;
$$;

drop trigger if exists dm_messages_guard_trigger on public.dm_messages;
create trigger dm_messages_guard_trigger
  before insert on public.dm_messages
  for each row execute function public.private_messages_guard();

drop trigger if exists group_messages_guard_trigger on public.group_messages;
create trigger group_messages_guard_trigger
  before insert on public.group_messages
  for each row execute function public.private_messages_guard();

-- Mensagem privada/de grupo não se edita: só soft delete (igual às salas).
create or replace function public.private_messages_no_edit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  new.id := old.id;
  new.author_id := old.author_id;
  new.body := old.body;
  new.created_at := old.created_at;
  if tg_table_name = 'dm_messages' then
    new.conversation_id := old.conversation_id;
  elsif tg_table_name = 'group_messages' then
    new.group_id := old.group_id;
  end if;
  if old.deleted_at is not null then
    new.deleted_at := old.deleted_at;
    new.deleted_by := old.deleted_by;
  elsif new.deleted_at is not null and new.deleted_by is null then
    new.deleted_by := auth.uid();
  end if;
  return new;
end;
$$;

drop trigger if exists dm_messages_no_edit_trigger on public.dm_messages;
create trigger dm_messages_no_edit_trigger
  before update on public.dm_messages
  for each row execute function public.private_messages_no_edit();

drop trigger if exists group_messages_no_edit_trigger on public.group_messages;
create trigger group_messages_no_edit_trigger
  before update on public.group_messages
  for each row execute function public.private_messages_no_edit();

-- ----------------------------------------------------------------------------
-- 6) RLS + PERMISSÕES
-- ----------------------------------------------------------------------------
alter table public.friendships      enable row level security;
alter table public.dm_conversations enable row level security;
alter table public.dm_messages      enable row level security;
alter table public.private_groups   enable row level security;
alter table public.group_members    enable row level security;
alter table public.group_messages   enable row level security;

revoke all on public.friendships from anon, authenticated;
grant select, insert, update, delete on public.friendships to authenticated;

revoke all on public.dm_conversations from anon, authenticated;
grant select on public.dm_conversations to authenticated;  -- criar é via RPC

revoke all on public.dm_messages from anon, authenticated;
grant select, insert, update on public.dm_messages to authenticated;

revoke all on public.private_groups from anon, authenticated;
grant select, update, delete on public.private_groups to authenticated;  -- criar via RPC

revoke all on public.group_members from anon, authenticated;
grant select, update, delete on public.group_members to authenticated;  -- convidar via RPC

revoke all on public.group_messages from anon, authenticated;
grant select, insert, update on public.group_messages to authenticated;

revoke execute on function public.get_or_create_dm(uuid) from anon, public;
revoke execute on function public.create_private_group(text, text) from anon, public;
revoke execute on function public.invite_to_group(bigint, uuid) from anon, public;
grant execute on function public.get_or_create_dm(uuid) to authenticated;
grant execute on function public.create_private_group(text, text) to authenticated;
grant execute on function public.invite_to_group(bigint, uuid) to authenticated;
revoke execute on function public.are_friends(uuid, uuid) from anon, public;
revoke execute on function public.has_block(uuid, uuid) from anon, public;
revoke execute on function public.is_group_member(bigint, uuid) from anon, public;
revoke execute on function public.is_group_owner(bigint, uuid) from anon, public;
grant execute on function public.are_friends(uuid, uuid) to authenticated;
grant execute on function public.has_block(uuid, uuid) to authenticated;
grant execute on function public.is_group_member(bigint, uuid) to authenticated;
grant execute on function public.is_group_owner(bigint, uuid) to authenticated;

-- --- friendships: só os dois envolvidos -------------------------------------
drop policy if exists friendships_select_involved on public.friendships;
create policy friendships_select_involved on public.friendships
  for select to authenticated
  using (auth.uid() in (requester_id, addressee_id));

drop policy if exists friendships_insert_own on public.friendships;
create policy friendships_insert_own on public.friendships
  for insert to authenticated
  with check (requester_id = auth.uid() and status in ('pending','blocked'));

drop policy if exists friendships_update_involved on public.friendships;
create policy friendships_update_involved on public.friendships
  for update to authenticated
  using (auth.uid() in (requester_id, addressee_id))
  with check (auth.uid() in (requester_id, addressee_id));

-- Cancelar pedido enviado / apagar relação recusada: qualquer envolvido.
drop policy if exists friendships_delete_involved on public.friendships;
create policy friendships_delete_involved on public.friendships
  for delete to authenticated
  using (auth.uid() in (requester_id, addressee_id));

-- --- chat privado: só os dois participantes ---------------------------------
drop policy if exists dm_conversations_select_participants on public.dm_conversations;
create policy dm_conversations_select_participants on public.dm_conversations
  for select to authenticated
  using (auth.uid() in (user_a, user_b));

drop policy if exists dm_messages_select_participants on public.dm_messages;
create policy dm_messages_select_participants on public.dm_messages
  for select to authenticated
  using (
    (deleted_at is null or author_id = auth.uid() or public.is_mod_or_admin())
    and exists (select 1 from public.dm_conversations c
                 where c.id = conversation_id
                   and auth.uid() in (c.user_a, c.user_b))
    and not exists (select 1 from public.blocks b
                     where b.blocker_id = auth.uid()
                       and b.blocked_id = dm_messages.author_id)
  );

-- Enviar: participante, amigo aceito do outro, sem bloqueio, conta ativa.
drop policy if exists dm_messages_insert_friend on public.dm_messages;
create policy dm_messages_insert_friend on public.dm_messages
  for insert to authenticated
  with check (
    author_id = auth.uid()
    and exists (
      select 1 from public.dm_conversations c
       where c.id = conversation_id
         and auth.uid() in (c.user_a, c.user_b)
         and public.are_friends(c.user_a, c.user_b)
         and not public.has_block(c.user_a, c.user_b))
  );

drop policy if exists dm_messages_soft_delete on public.dm_messages;
create policy dm_messages_soft_delete on public.dm_messages
  for update to authenticated
  using (author_id = auth.uid() or public.is_mod_or_admin())
  with check (author_id = auth.uid() or public.is_mod_or_admin());

-- --- grupos privados: só membros ativos (convidado vê o convite) ------------
drop policy if exists private_groups_select_member on public.private_groups;
create policy private_groups_select_member on public.private_groups
  for select to authenticated
  using (
    owner_id = auth.uid()
    or exists (select 1 from public.group_members gm
                where gm.group_id = private_groups.id
                  and gm.user_id = auth.uid())
  );

drop policy if exists private_groups_update_owner on public.private_groups;
create policy private_groups_update_owner on public.private_groups
  for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

drop policy if exists private_groups_delete_owner on public.private_groups;
create policy private_groups_delete_owner on public.private_groups
  for delete to authenticated
  using (owner_id = auth.uid());

-- Membros: quem está no grupo (ativo ou convidado) vê a lista;
-- convidado aceita/recusa o próprio convite; dono remove; membro sai.
drop policy if exists group_members_select_member on public.group_members;
create policy group_members_select_member on public.group_members
  for select to authenticated
  using (
    user_id = auth.uid()
    or public.is_group_member(group_id, auth.uid())
    or public.is_group_owner(group_id, auth.uid())
  );

drop policy if exists group_members_update_own_invite on public.group_members;
create policy group_members_update_own_invite on public.group_members
  for update to authenticated
  using (user_id = auth.uid() and status = 'invited')
  with check (user_id = auth.uid() and status = 'active' and role = 'member');

drop policy if exists group_members_delete_own_or_owner on public.group_members;
create policy group_members_delete_own_or_owner on public.group_members
  for delete to authenticated
  using (
    (user_id = auth.uid() and role = 'member')          -- sair / recusar convite
    or public.is_group_owner(group_id, auth.uid())      -- dono remove
  );

drop policy if exists group_messages_select_member on public.group_messages;
create policy group_messages_select_member on public.group_messages
  for select to authenticated
  using (
    public.is_group_member(group_id, auth.uid())
    and (deleted_at is null or author_id = auth.uid() or public.is_mod_or_admin())
    and not exists (select 1 from public.blocks b
                     where b.blocker_id = auth.uid()
                       and b.blocked_id = group_messages.author_id)
  );

drop policy if exists group_messages_insert_member on public.group_messages;
create policy group_messages_insert_member on public.group_messages
  for insert to authenticated
  with check (
    author_id = auth.uid()
    and public.is_group_member(group_id, auth.uid())
  );

drop policy if exists group_messages_soft_delete on public.group_messages;
create policy group_messages_soft_delete on public.group_messages
  for update to authenticated
  using (author_id = auth.uid() or public.is_mod_or_admin())
  with check (author_id = auth.uid() or public.is_mod_or_admin());

-- ----------------------------------------------------------------------------
-- 7) REALTIME (respeita o RLS): DM, grupo e pedidos de amizade ao vivo
-- ----------------------------------------------------------------------------
alter table public.dm_messages    replica identity full;
alter table public.group_messages replica identity full;
alter table public.friendships    replica identity full;

do $$
declare
  t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['dm_messages','group_messages','friendships'] loop
      if not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime'
                        and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 8) RETENÇÃO: DM e mensagens de grupo também somem depois de 90 dias
--    (mesma regra das salas). Atualiza a função de limpeza existente.
-- ----------------------------------------------------------------------------
create or replace function public.cleanup_old_data()
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.messages       where created_at < now() - interval '90 days';
  delete from public.dm_messages    where created_at < now() - interval '90 days';
  delete from public.group_messages where created_at < now() - interval '90 days';
  delete from public.reports
   where status in ('reviewed','actioned','dismissed')
     and created_at < now() - interval '180 days';
end;
$$;
revoke execute on function public.cleanup_old_data() from anon, authenticated;

-- ----------------------------------------------------------------------------
-- 9) FOTO DE PERFIL: bucket 'avatars' no Storage
--    Leitura pública (a foto aparece no perfil/busca/chat para todo mundo);
--    escrita só do dono, e só dentro da pasta com o próprio id:
--      avatars/<id-do-usuario>/avatar.jpg
--    Limite: 2 MB por arquivo, só imagem (jpg/png/webp). O app já reduz
--    a foto para ~256px antes de enviar, então o arquivo fica bem menor.
--    Se este bloco der erro no seu projeto, crie o bucket na mão:
--    painel -> Storage -> New bucket -> nome "avatars", Public bucket ligado,
--    e rode este arquivo de novo (as políticas abaixo são recriadas).
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 2097152,
        array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set public = true,
      file_size_limit = 2097152,
      allowed_mime_types = array['image/jpeg','image/png','image/webp'];

drop policy if exists avatars_leitura_publica on storage.objects;
create policy avatars_leitura_publica on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'avatars');

drop policy if exists avatars_enviar_propria_pasta on storage.objects;
create policy avatars_enviar_propria_pasta on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists avatars_atualizar_propria_pasta on storage.objects;
create policy avatars_atualizar_propria_pasta on storage.objects
  for update to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists avatars_apagar_propria_pasta on storage.objects;
create policy avatars_apagar_propria_pasta on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'avatars'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ============================================================================
-- FIM. Depois de rodar, confira no app: Caçadores ganha as abas
-- Amigos, Conversas e Grupos, e o perfil ganha classe principal + foto.
-- ============================================================================
