-- «Наши дела»: вишлист для гостей (друзья и родные), «Скинуться вместе», напоминание о дне рождения.
-- Выполнить один раз: SQL Editor -> New query -> вставить файл -> Run. Повторный запуск безопасен.
--
-- Кто что видит:
--   владелец желания — никогда не видит, кто что выбрал;
--   партнёр — видит все брони на желаниях владельца (свои и гостей);
--   гость — видит открытые для гостей желания и брони на них, с именами.
-- Гости не входят в пару, поэтому всё для них идёт через функции ниже (security definer).

-- ---------------------------------------------------------------- желания: видимость для гостей
alter table public.wishes add column if not exists guests_visible boolean not null default true;
grant update (guests_visible) on public.wishes to authenticated;

-- ---------------------------------------------------------------- ссылки и гости
create table if not exists public.wish_shares (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null unique references public.members(id) on delete cascade,
  token         text not null unique default substr(replace(gen_random_uuid()::text, '-', ''), 1, 12),
  birthday      date,                                  -- год не важен, храним как 2000-ММ-ДД
  auto_visible  boolean not null default true,         -- новые желания сразу видны гостям
  created_at    timestamptz not null default now()
);

-- Новое желание видно гостям, только если у владельца включено «Новые желания сразу видны гостям»
create or replace function public.wish_default_visibility() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  select coalesce(s.auto_visible, true) into new.guests_visible
  from (select 1) x left join public.wish_shares s on s.owner_id = new.owner_id;
  return new;
end $$;
drop trigger if exists wishes_default_visibility on public.wishes;
create trigger wishes_default_visibility before insert on public.wishes
  for each row execute function public.wish_default_visibility();

create table if not exists public.wish_guests (
  share_id     uuid not null references public.wish_shares(id) on delete cascade,
  user_id      uuid not null references auth.users(id) on delete cascade,
  tg_id        bigint,
  name         text not null,
  first_seen   timestamptz not null default now(),
  last_seen    timestamptz not null default now(),
  reminded_on  date,
  primary key (share_id, user_id)
);

-- ---------------------------------------------------------------- брони: «Подарю» и «Скинуться»
create table if not exists public.wish_claims (
  id          uuid primary key default gen_random_uuid(),
  wish_id     uuid not null references public.wishes(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  tg_id       bigint,
  name        text not null,
  kind        text not null check (kind in ('gift', 'group')),
  created_at  timestamptz not null default now(),
  unique (wish_id, user_id)
);
create index if not exists wish_claims_wish_idx on public.wish_claims (wish_id);

-- Переносим брони из старой таблицы (v11) и убираем её
do $$
begin
  if to_regclass('public.wish_reservations') is not null then
    insert into public.wish_claims (wish_id, user_id, tg_id, name, kind, created_at)
    select r.wish_id, m.user_id, m.tg_id, m.name, 'gift', r.created_at
    from public.wish_reservations r join public.members m on m.id = r.giver_id
    on conflict (wish_id, user_id) do nothing;
    drop table public.wish_reservations;
  end if;
end $$;

alter table public.wish_shares enable row level security;   -- политик нет: только через функции
alter table public.wish_guests enable row level security;   -- политик нет: только через функции
alter table public.wish_claims enable row level security;

-- Читать брони может тот, кто бронировал, и партнёр владельца. Сам владелец — нет.
-- Писать — только через claim_wish / unclaim_wish.
drop policy if exists claims_select on public.wish_claims;
create policy claims_select on public.wish_claims for select to authenticated
  using (
    user_id = auth.uid()
    or exists (select 1 from public.wishes w
               where w.id = wish_id and w.couple_id = public.my_couple() and w.owner_id <> public.my_member())
  );

-- ---------------------------------------------------------------- функции владельца

create or replace function public.wish_share_get() returns jsonb
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member(); s public.wish_shares;
begin
  if mid is null then raise exception 'not a member'; end if;
  insert into public.wish_shares (owner_id) values (mid) on conflict (owner_id) do nothing;
  select * into s from public.wish_shares where owner_id = mid;
  return jsonb_build_object(
    'token', s.token, 'birthday', s.birthday, 'auto_visible', s.auto_visible,
    'guests', coalesce((select jsonb_agg(jsonb_build_object('name', g.name, 'last_seen', g.last_seen) order by g.last_seen desc)
                        from public.wish_guests g where g.share_id = s.id), '[]'::jsonb)
  );
end $$;

create or replace function public.wish_share_update(p_birthday date, p_auto boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.wish_share_get();
  update public.wish_shares set birthday = p_birthday, auto_visible = coalesce(p_auto, true)
  where owner_id = public.my_member();
  return public.wish_share_get();
end $$;

-- Новая ссылка: старая перестаёт работать, гости теряют доступ. Их брони остаются.
create or replace function public.wish_share_reset() returns jsonb
language plpgsql security definer set search_path = public as $$
declare sid uuid;
begin
  perform public.wish_share_get();
  update public.wish_shares set token = substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)
  where owner_id = public.my_member() returning id into sid;
  delete from public.wish_guests where share_id = sid;
  return public.wish_share_get();
end $$;

-- ---------------------------------------------------------------- функции гостя

-- Открыть ссылку: гость запоминается; участник пары получает свою роль и продолжает в обычном приложении.
create or replace function public.guest_open(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.wish_shares; o public.members; mm public.members;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select * into s from public.wish_shares where token = p_token;
  if s.id is null then return null; end if;
  select * into o from public.members where id = s.owner_id;
  select * into mm from public.members where user_id = auth.uid();
  if mm.id is not null and mm.couple_id = o.couple_id then
    return jsonb_build_object('role', case when mm.id = o.id then 'owner' else 'partner' end, 'owner_slot', o.slot);
  end if;
  insert into public.wish_guests (share_id, user_id, tg_id, name)
  values (s.id, auth.uid(), public.jwt_tg_id(), coalesce(mm.name, public.jwt_name()))
  on conflict (share_id, user_id) do update set last_seen = now(), tg_id = excluded.tg_id, name = excluded.name;
  return jsonb_build_object('role', 'guest', 'share_id', s.id);
end $$;

-- Вишлисты, которые человеку открыли (для входа без ссылки, например из сообщения бота)
create or replace function public.guest_lists() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('share_id', s.id, 'owner_name', o.name) order by g.last_seen desc), '[]'::jsonb)
  from public.wish_guests g
  join public.wish_shares s on s.id = g.share_id
  join public.members o on o.id = s.owner_id
  where g.user_id = auth.uid();
$$;

create or replace function public.guest_wishlist(p_share uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.wish_shares; o public.members;
begin
  if not exists (select 1 from public.wish_guests where share_id = p_share and user_id = auth.uid()) then
    raise exception 'no access';
  end if;
  update public.wish_guests set last_seen = now() where share_id = p_share and user_id = auth.uid();
  select * into s from public.wish_shares where id = p_share;
  select * into o from public.members where id = s.owner_id;
  return jsonb_build_object(
    'owner_name', o.name, 'owner_slot', o.slot, 'birthday', s.birthday,
    'wishes', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', w.id, 'title', w.title, 'price', w.price, 'link', w.link, 'want', w.want, 'note', w.note, 'photo', w.photo,
        'claims', coalesce((select jsonb_agg(jsonb_build_object('name', c.name, 'kind', c.kind, 'mine', c.user_id = auth.uid()) order by c.created_at)
                            from public.wish_claims c where c.wish_id = w.id), '[]'::jsonb)
      ) order by w.created_at desc)
      from public.wishes w
      where w.owner_id = s.owner_id and w.guests_visible and not w.gifted
    ), '[]'::jsonb)
  );
end $$;

-- ---------------------------------------------------------------- брони (для партнёра и гостей)

create or replace function public.wish_access(p_wish uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.wishes w
    where w.id = p_wish and not w.gifted and (
      (w.couple_id = public.my_couple() and w.owner_id <> public.my_member())
      or (w.guests_visible and exists (
            select 1 from public.wish_shares s join public.wish_guests g on g.share_id = s.id
            where s.owner_id = w.owner_id and g.user_id = auth.uid()))
    )
  );
$$;

create or replace function public.wish_claims_of(p_wish uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'kind', c.kind, 'mine', c.user_id = auth.uid()) order by c.created_at), '[]'::jsonb)
  from public.wish_claims c where c.wish_id = p_wish;
$$;

-- p_kind: 'gift' — дарю сам (только если подарок свободен), 'group' — скидываюсь (если никто не дарит целиком)
create or replace function public.claim_wish(p_wish uuid, p_kind text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w public.wishes; mm public.members; nm text; tg bigint; owner_name text;
begin
  if p_kind not in ('gift', 'group') then raise exception 'bad kind'; end if;
  if not public.wish_access(p_wish) then raise exception 'no access'; end if;
  select * into w from public.wishes where id = p_wish for update;   -- две брони одновременно не пройдут
  select * into mm from public.members where user_id = auth.uid();
  nm := coalesce(mm.name, public.jwt_name());
  tg := coalesce(mm.tg_id, public.jwt_tg_id());
  if p_kind = 'gift' and exists (select 1 from public.wish_claims where wish_id = p_wish and user_id <> auth.uid()) then
    raise exception 'taken';
  end if;
  if p_kind = 'group' and exists (select 1 from public.wish_claims where wish_id = p_wish and user_id <> auth.uid() and kind = 'gift') then
    raise exception 'taken';
  end if;
  insert into public.wish_claims (wish_id, user_id, tg_id, name, kind)
  values (p_wish, auth.uid(), tg, nm, p_kind)
  on conflict (wish_id, user_id) do update set kind = excluded.kind, name = excluded.name, tg_id = excluded.tg_id;

  -- Тем, кто уже скидывается, бот пишет о новом участнике. Владельцу — никогда.
  if p_kind = 'group' then
    select name into owner_name from public.members where id = w.owner_id;
    insert into public.outbox (tg_id, text)
    select c.tg_id, nm || ' тоже скидывается на «' || w.title || '» для ' || owner_name
    from public.wish_claims c
    where c.wish_id = p_wish and c.user_id <> auth.uid() and c.kind = 'group' and c.tg_id is not null;
  end if;
  return public.wish_claims_of(p_wish);
end $$;

create or replace function public.unclaim_wish(p_wish uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  delete from public.wish_claims where wish_id = p_wish and user_id = auth.uid();
  return public.wish_claims_of(p_wish);
end $$;

-- ---------------------------------------------------------------- напоминание о дне рождения
-- Раз в день: гостям, которые ещё ничего не выбрали, за 7 дней до дня рождения владельца.

create or replace function public.wish_birthday_reminders() returns void
language plpgsql security definer set search_path = public as $$
begin
  with due as (
    select g.share_id, g.user_id, g.tg_id, o.name as owner_name
    from public.wish_shares s
    join public.members o on o.id = s.owner_id
    join public.wish_guests g on g.share_id = s.id
    where s.birthday is not null and g.tg_id is not null
      and (s.birthday + make_interval(years => date_part('year', age(current_date, s.birthday))::int + 1))::date - current_date = 7
      and (g.reminded_on is null or g.reminded_on < current_date - 30)
      and not exists (select 1 from public.wish_claims c join public.wishes w on w.id = c.wish_id
                      where w.owner_id = s.owner_id and c.user_id = g.user_id)
  ), mark as (
    update public.wish_guests g set reminded_on = current_date
    from due where g.share_id = due.share_id and g.user_id = due.user_id
    returning 1
  )
  insert into public.outbox (tg_id, text)
  select tg_id, 'Через неделю день рождения у ' || owner_name || '. Подарок из вишлиста ещё не выбран — загляните, пока есть свободные 🎁'
  from due;
end $$;

select cron.schedule('nashi-dela-wish-birthdays', '0 7 * * *', $$ select public.wish_birthday_reminders(); $$);

-- ---------------------------------------------------------------- права на функции

revoke all on function public.wish_share_get(), public.wish_share_update(date, boolean), public.wish_share_reset(),
  public.guest_open(text), public.guest_lists(), public.guest_wishlist(uuid), public.wish_access(uuid),
  public.wish_claims_of(uuid), public.claim_wish(uuid, text), public.unclaim_wish(uuid),
  public.wish_birthday_reminders() from public, anon;
grant execute on function public.wish_share_get(), public.wish_share_update(date, boolean), public.wish_share_reset(),
  public.guest_open(text), public.guest_lists(), public.guest_wishlist(uuid),
  public.claim_wish(uuid, text), public.unclaim_wish(uuid) to authenticated;
-- Служебные: вызываются только изнутри функций выше и из cron
revoke all on function public.wish_access(uuid), public.wish_claims_of(uuid), public.wish_birthday_reminders() from authenticated;

-- ---------------------------------------------------------------- фото для гостей

create or replace function public.guest_can_see_photo(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.wishes w
    join public.wish_shares s on s.owner_id = w.owner_id
    join public.wish_guests g on g.share_id = s.id
    where w.photo = p_name and w.guests_visible and g.user_id = auth.uid()
  );
$$;
revoke all on function public.guest_can_see_photo(text) from public, anon;
grant execute on function public.guest_can_see_photo(text) to authenticated;

drop policy if exists wishes_photos_guest on storage.objects;
create policy wishes_photos_guest on storage.objects for select to authenticated
  using (bucket_id = 'wishes' and public.guest_can_see_photo(name));

-- ---------------------------------------------------------------- realtime: партнёр сразу видит брони гостей

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'wish_claims') then
    alter publication supabase_realtime add table public.wish_claims;
  end if;
end $$;
