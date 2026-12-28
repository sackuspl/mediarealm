-- Miesięczne podsumowania mediów (osobno od okresów wyceny).
-- Uruchom całość w Supabase: SQL Editor -> New query -> wklej -> Run. Można uruchomić ponownie, nic nie kasuje.
--
-- Zasady, których pilnuje baza:
--  * medium pisze podsumowanie bieżącego miesiąca i może je zmieniać do końca miesiąca,
--  * po końcu miesiąca podsumowanie jest zablokowane i czeka na opiekuna,
--  * nowe otwiera się dopiero, gdy opiekun przyjmie poprzednie; jeśli medium nic nie napisało, nic go nie blokuje,
--  * opiekun może odesłać podsumowanie do poprawy: medium edytuje je wtedy i wysyła ponownie.
-- Stara tabela summaries (podsumowania okresów) zostaje bez zmian.

begin;

-- typ media_id bierzemy z tabeli media, żeby klucz obcy zawsze pasował
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into strict t
    from pg_attribute a
   where a.attrelid = 'public.media'::regclass and a.attname = 'id' and not a.attisdropped;
  execute format($f$
    create table if not exists public.monthly_summaries (
      id          uuid primary key default gen_random_uuid(),
      media_id    %s not null references public.media(id) on delete cascade,
      month       date not null check (extract(day from month) = 1),
      author_id   uuid references public.profiles(id) on delete set null,
      description text not null default '',
      links       jsonb not null default '[]' check (jsonb_typeof(links) = 'array'),
      files       jsonb not null default '[]' check (jsonb_typeof(files) = 'array'),
      rev         int not null default 1,
      updated_at  timestamptz not null default now(),
      returned_at timestamptz,
      return_note text not null default '',
      resent_at   timestamptz,
      accepted_at timestamptz,
      unique (media_id, month)
    )$f$, t);
end $$;

-- bieżący miesiąc według czasu polskiego; pierwsze miesięczne podsumowanie jest za styczeń 2027
create or replace function public.ms_month() returns date
language sql stable set search_path = '' as $$
  select greatest(date_trunc('month', now() at time zone 'Europe/Warsaw')::date, date '2027-01-01')
$$;

create or replace function public.ms_is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.role::text = 'admin')
$$;

create or replace function public.ms_my_media() returns text
language sql stable security definer set search_path = '' as $$
  select p.media_id::text from public.profiles p where p.id = auth.uid() and p.role::text <> 'admin'
$$;

-- miesiąc, który medium może teraz edytować: odesłany do poprawy albo bieżący; null = czeka na opiekuna
create or replace function public.ms_open_month() returns date
language sql stable security definer set search_path = '' as $$
  select case when o.month is null then public.ms_month()
              when o.returned_at is not null then o.month end
    from (select 1) one
    left join lateral (
      select s.month, s.returned_at from public.monthly_summaries s
       where s.media_id::text = public.ms_my_media() and s.accepted_at is null and s.month < public.ms_month()
       order by s.month limit 1) o on true
$$;

-- zapis przez medium; p_rev = wersja, którą widziało (0 = jeszcze żadnej), p_send = wyślij ponownie po poprawkach
create or replace function public.save_monthly_summary(
  p_month date, p_rev int, p_description text, p_links jsonb, p_files jsonb, p_send boolean default false)
returns public.monthly_summaries
language plpgsql security definer set search_path = '' as $$
declare
  v_media text := public.ms_my_media();
  v_open  date;
  v_empty boolean;
  r       public.monthly_summaries;
begin
  if v_media is null then raise exception 'Brak uprawnień do podsumowania.'; end if;
  perform pg_advisory_xact_lock(hashtext('monthly_summaries:' || v_media));

  v_open := public.ms_open_month();
  if v_open is null or v_open is distinct from p_month then
    raise exception 'To podsumowanie jest już wysłane i nie można go zmienić. Odśwież stronę.' using errcode = 'MS423';
  end if;
  if exists (select 1 from jsonb_array_elements(p_files) f
              where not starts_with(coalesce(f->>'path', ''), v_media || '/monthly/')) then
    raise exception 'Nieprawidłowa ścieżka pliku.';
  end if;

  select * into r from public.monthly_summaries s where s.media_id::text = v_media and s.month = p_month for update;
  if r.id is not null and r.rev is distinct from p_rev then
    raise exception 'Ktoś z Twojego medium zapisał w międzyczasie inną wersję.' using errcode = 'MS409';
  end if;

  v_empty := btrim(p_description) = '' and jsonb_array_length(p_links) = 0 and jsonb_array_length(p_files) = 0;
  if v_empty and r.returned_at is not null then
    raise exception 'Podsumowanie odesłane do poprawy nie może być puste.';
  end if;
  if v_empty then
    delete from public.monthly_summaries where id = r.id;
    return null;
  end if;

  if r.id is null then
    insert into public.monthly_summaries (media_id, month, author_id, description, links, files)
    select m.id, p_month, auth.uid(), p_description, p_links, p_files from public.media m where m.id::text = v_media
    returning * into r;
  else
    update public.monthly_summaries s
       set author_id = auth.uid(), description = p_description, links = p_links, files = p_files,
           rev = s.rev + 1, updated_at = now(),
           returned_at = case when p_send then null else s.returned_at end,
           resent_at = case when p_send and s.returned_at is not null then now() else s.resent_at end
     where s.id = r.id
    returning * into r;
  end if;
  return r;
end $$;

create or replace function public.accept_monthly_summary(p_id uuid) returns public.monthly_summaries
language plpgsql security definer set search_path = '' as $$
declare r public.monthly_summaries;
begin
  if not public.ms_is_admin() then raise exception 'Brak uprawnień.'; end if;
  update public.monthly_summaries s set accepted_at = now(), returned_at = null
   where s.id = p_id and s.accepted_at is null and s.month < public.ms_month()
  returning * into r;
  if r.id is null then raise exception 'Tego podsumowania nie można przyjąć. Odśwież stronę.'; end if;
  return r;
end $$;

create or replace function public.return_monthly_summary(p_id uuid, p_note text) returns public.monthly_summaries
language plpgsql security definer set search_path = '' as $$
declare r public.monthly_summaries;
begin
  if not public.ms_is_admin() then raise exception 'Brak uprawnień.'; end if;
  if btrim(coalesce(p_note, '')) = '' then raise exception 'Napisz, co medium ma poprawić.'; end if;
  update public.monthly_summaries s set returned_at = now(), return_note = btrim(p_note)
   where s.id = p_id and s.accepted_at is null and s.returned_at is null and s.month < public.ms_month()
  returning * into r;
  if r.id is null then raise exception 'Tego podsumowania nie można odesłać. Odśwież stronę.'; end if;
  return r;
end $$;

-- dostęp: odczyt przez RLS, zapis wyłącznie przez funkcje powyżej
alter table public.monthly_summaries enable row level security;
revoke all on public.monthly_summaries from anon, authenticated;
grant select on public.monthly_summaries to authenticated;
drop policy if exists ms_read on public.monthly_summaries;
create policy ms_read on public.monthly_summaries for select to authenticated
  using ((select public.ms_is_admin()) or media_id::text = (select public.ms_my_media()));

revoke all on function public.ms_month(), public.ms_is_admin(), public.ms_my_media(), public.ms_open_month(),
  public.save_monthly_summary(date, int, text, jsonb, jsonb, boolean),
  public.accept_monthly_summary(uuid), public.return_monthly_summary(uuid, text) from public, anon;
grant execute on function public.ms_month(), public.ms_is_admin(), public.ms_my_media(), public.ms_open_month(),
  public.save_monthly_summary(date, int, text, jsonb, jsonb, boolean),
  public.accept_monthly_summary(uuid), public.return_monthly_summary(uuid, text) to authenticated;

-- screeny: folder <medium>/monthly/<RRRR-MM>/ w istniejącym zasobniku materials
drop policy if exists ms_files_read on storage.objects;
create policy ms_files_read on storage.objects for select to authenticated
  using (bucket_id = 'materials' and (storage.foldername(name))[2] = 'monthly'
    and ((select public.ms_is_admin()) or (storage.foldername(name))[1] = (select public.ms_my_media())));
drop policy if exists ms_files_add on storage.objects;
create policy ms_files_add on storage.objects for insert to authenticated
  with check (bucket_id = 'materials' and (storage.foldername(name))[2] = 'monthly'
    and (storage.foldername(name))[1] = (select public.ms_my_media())
    and (storage.foldername(name))[3] = (select to_char(public.ms_open_month(), 'YYYY-MM')));
drop policy if exists ms_files_delete on storage.objects;
create policy ms_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'materials' and (storage.foldername(name))[2] = 'monthly'
    and ((select public.ms_is_admin())
      or ((storage.foldername(name))[1] = (select public.ms_my_media())
        and (storage.foldername(name))[3] = (select to_char(public.ms_open_month(), 'YYYY-MM')))));

commit;

notify pgrst, 'reload schema';
