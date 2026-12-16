-- ============================================================================
-- DSant Monster Dex — correção: nome reservado para o admin
-- ----------------------------------------------------------------------------
-- Problema: ao editar o perfil, o app salvava com "upsert". No Postgres o
-- upsert dispara o gatilho de INSERT (antes de virar UPDATE no conflito), e
-- o ramo INSERT do profiles_guard barrava nome reservado sem exceção. Era
-- isso que impedia o admin de manter/voltar para o nome "DSanto" ao editar
-- o perfil, forçando a troca para outro nome (ex.: dsant30).
--
-- Correção (idempotente, pode rodar mais de uma vez):
--   * nome reservado continua barrado para caçador comum e moderador;
--   * admin (role = 'admin') pode usar nome reservado, inclusive trocando
--     o nome atual por um reservado;
--   * editar o perfil sem mudar o nome nunca é barrado por nome reservado
--     (quem já tem o nome mantém o nome);
--   * o ramo INSERT reconhece o upsert de um perfil que já existe e trata
--     como edição, sem deixar ninguém escalar o próprio role/status.
--
-- Como rodar: Supabase -> SQL Editor -> New query -> colar tudo -> Run.
-- Esperado: "Success. No rows returned".
-- Depois disso, basta editar o perfil no Dex e trocar o nome para DSanto.
-- ============================================================================

create or replace function public.profiles_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_reserved text[] := array['admin','administrador','moderador','mod','dsanto',
                             'dsant','yuri','suporte','sistema','monsterdex',
                             'dsantmonsterdex','oficial'];
  v_existente public.profiles%rowtype;
begin
  if auth.uid() is null then
    return new;  -- SQL Editor / manutenção
  end if;

  if tg_op = 'INSERT' then
    select * into v_existente from public.profiles where id = new.id;
    if found then
      -- Upsert de perfil que já existe = edição, não cadastro novo.
      if not public.is_admin() then
        new.role := v_existente.role;
        new.status := v_existente.status;
        new.muted_until := v_existente.muted_until;
      end if;
      if lower(trim(new.hunter_name)) = any (v_reserved)
         and lower(trim(v_existente.hunter_name)) <> lower(trim(new.hunter_name))
         and not public.is_admin() then
        raise exception 'Este nome de caçador é reservado para a equipe.';
      end if;
      return new;
    end if;
    if new.role <> 'hunter' or new.status <> 'active' or new.muted_until is not null then
      raise exception 'Perfil novo sempre começa como caçador ativo.';
    end if;
    if lower(trim(new.hunter_name)) = any (v_reserved) then
      raise exception 'Este nome de caçador é reservado para a equipe.';
    end if;
  else  -- UPDATE
    new.id := old.id;
    new.created_at := old.created_at;
    -- Nome reservado: só admin troca para um; manter o nome atual passa.
    if lower(trim(new.hunter_name)) = any (v_reserved)
       and lower(trim(old.hunter_name)) <> lower(trim(new.hunter_name))
       and not public.is_admin() then
      raise exception 'Este nome de caçador é reservado para a equipe.';
    end if;
    if not public.is_mod_or_admin() then
      new.role := old.role;
      new.status := old.status;
      new.muted_until := old.muted_until;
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
