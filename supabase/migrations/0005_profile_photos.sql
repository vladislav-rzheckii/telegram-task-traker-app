-- «Наши дела»: фото профилей из Telegram.
-- Функция tg-auth при каждом входе записывает photo_url из initData в profiles (через service role).
-- Выполнить один раз: SQL Editor -> New query -> вставить файл -> Run. Повторный запуск безопасен.
-- Запускать ДО обновления tg-auth (иначе функция входа просто пишет ошибку в лог и продолжает работать).

create table if not exists public.profiles (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  photo       text check (photo is null or (photo ~ '^https://' and length(photo) <= 500)),
  updated_at  timestamptz not null default now()
);
alter table public.profiles enable row level security;

-- Фото видно: своё, партнёра и тех, чьи брони человек видит (партнёр видит брони гостей).
-- Подзапросы сами подчиняются RLS members и wish_claims. Гости получают фото через функции ниже.
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select to authenticated
  using (
    user_id = auth.uid()
    or exists (select 1 from public.members m where m.user_id = profiles.user_id)
    or exists (select 1 from public.wish_claims c where c.user_id = profiles.user_id)
  );
revoke insert, update, delete on public.profiles from anon, authenticated;

create or replace function public.photo_of(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select photo from public.profiles where user_id = p_user;
$$;
revoke all on function public.photo_of(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------- me(): + фото своё и партнёра

create or replace function public.me() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m public.members; c public.couples; p public.members;
begin
  select * into m from public.members where user_id = auth.uid();
  if m.id is null then return null; end if;
  select * into c from public.couples where id = m.couple_id;
  select * into p from public.members where couple_id = m.couple_id and id <> m.id;
  return jsonb_build_object(
    'member_id', m.id, 'slot', m.slot, 'name', m.name, 'photo', public.photo_of(m.user_id),
    'couple_id', c.id, 'invite_code', c.invite_code, 'tz', c.tz, 'morning_time', c.morning_time,
    'partner', case when p.id is null then null
                    else jsonb_build_object('id', p.id, 'slot', p.slot, 'name', p.name, 'photo', public.photo_of(p.user_id)) end
  );
end $$;

-- ---------------------------------------------------------------- вишлист: + фото в бронях и списке гостей

create or replace function public.wish_claims_of(p_wish uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'kind', c.kind, 'mine', c.user_id = auth.uid(), 'photo', public.photo_of(c.user_id))
                            order by c.created_at), '[]'::jsonb)
  from public.wish_claims c where c.wish_id = p_wish;
$$;

create or replace function public.wish_share_get() returns jsonb
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member(); s public.wish_shares;
begin
  if mid is null then raise exception 'not a member'; end if;
  insert into public.wish_shares (owner_id) values (mid) on conflict (owner_id) do nothing;
  select * into s from public.wish_shares where owner_id = mid;
  return jsonb_build_object(
    'token', s.token, 'birthday', s.birthday, 'auto_visible', s.auto_visible,
    'guests', coalesce((select jsonb_agg(jsonb_build_object('name', g.name, 'last_seen', g.last_seen, 'photo', public.photo_of(g.user_id)) order by g.last_seen desc)
                        from public.wish_guests g where g.share_id = s.id), '[]'::jsonb)
  );
end $$;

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
    'owner_name', o.name, 'owner_slot', o.slot, 'owner_photo', public.photo_of(o.user_id), 'birthday', s.birthday,
    'me_photo', public.photo_of(auth.uid()),
    'wishes', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', w.id, 'title', w.title, 'price', w.price, 'link', w.link, 'want', w.want, 'note', w.note, 'photo', w.photo,
        'claims', public.wish_claims_of(w.id)
      ) order by w.created_at desc)
      from public.wishes w
      where w.owner_id = s.owner_id and w.guests_visible and not w.gifted
    ), '[]'::jsonb)
  );
end $$;

grant execute on function public.me(), public.wish_share_get(), public.guest_wishlist(uuid) to authenticated;
