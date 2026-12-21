-- DSant Monster Dex — provas de conquistas/coroas (v7.17)
-- Rodar no Supabase: SQL Editor -> New query -> colar -> Run.
-- Cria bucket PRIVADO 'provas' (foto de prova de conquista/coroa),
-- políticas: dono envia/atualiza/apaga na própria pasta; leitura só
-- para caçadores LOGADOS (prova aparece no perfil, nunca deslogado).
-- E a coluna profiles.conquistas (resumo público entre logados).
-- Não apaga nada. Pode rodar mais de uma vez.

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

alter table public.profiles
  add column if not exists conquistas jsonb not null default '{}'::jsonb;
