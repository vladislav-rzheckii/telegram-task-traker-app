-- «Наши дела»: вишлист (Подарки, Посмотреть, Вместе) и личные задачи.
-- Выполнить один раз: SQL Editor -> New query -> вставить файл -> Run. Повторный запуск безопасен.

-- ---------------------------------------------------------------- личные задачи
-- Задача «Купить подарок» видна только тому, кто её создал, иначе партнёр узнает о сюрпризе.
alter table public.tasks add column if not exists private boolean not null default false;
grant update (private) on public.tasks to authenticated;

drop policy if exists tasks_all on public.tasks;
create policy tasks_all on public.tasks for all to authenticated
  using (couple_id = public.my_couple() and (not private or created_by = public.my_member()))
  with check (couple_id = public.my_couple() and (not private or created_by = public.my_member()));

-- Партнёр не получает уведомлений о личных задачах
create or replace function public.tasks_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare actor public.members; partner public.members; msg text;
begin
  if new.private then return new; end if;
  select * into actor from public.members where user_id = auth.uid();
  if actor.id is null then return new; end if;
  select * into partner from public.members where couple_id = new.couple_id and id <> actor.id;
  if partner.id is null then return new; end if;
  if new.who not in (partner.slot, 'both') then return new; end if;

  if tg_op = 'INSERT' then
    msg := actor.name || ' добавил(а) задачу: ' || new.title;
  elsif (new.done and not old.done) or (new.last_done is distinct from old.last_done and new.last_done is not null) then
    msg := actor.name || ' выполнил(а): ' || new.title;
  elsif cardinality(new.thanks) > cardinality(old.thanks) then
    msg := actor.name || ' говорит спасибо за: ' || new.title;
  elsif new.title <> old.title or new.who <> old.who
     or new.due_date is distinct from old.due_date or new.due_time is distinct from old.due_time then
    msg := actor.name || ' изменил(а) задачу: ' || new.title;
  end if;

  if msg is not null then
    insert into public.outbox (tg_id, text) values (partner.tg_id, msg);
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------- таблицы

-- Подарки: желания каждого из пары
create table if not exists public.wishes (
  id          uuid primary key default gen_random_uuid(),
  couple_id   uuid not null default public.my_couple() references public.couples(id) on delete cascade,
  owner_id    uuid not null default public.my_member() references public.members(id) on delete cascade,
  title       text not null check (length(title) between 1 and 140),
  price       numeric(12, 2) check (price >= 0),
  link        text check (length(link) <= 1000),
  photo       text,                                   -- путь в хранилище wishes: <couple_id>/<файл>.jpg
  want        smallint not null default 2 check (want between 1 and 3),
  note        text check (length(note) <= 500),
  gifted      boolean not null default false,
  gifted_at   timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists wishes_couple_idx on public.wishes (couple_id, created_at);

-- Кто готовит подарок. Видно только дарителю, владелец желания эти строки не получает.
create table if not exists public.wish_reservations (
  wish_id     uuid primary key references public.wishes(id) on delete cascade,
  couple_id   uuid not null default public.my_couple() references public.couples(id) on delete cascade,
  giver_id    uuid not null default public.my_member() references public.members(id) on delete cascade,
  created_at  timestamptz not null default now()
);

-- Посмотреть: фильмы и сериалы на двоих
create table if not exists public.watch_items (
  id          uuid primary key default gen_random_uuid(),
  couple_id   uuid not null default public.my_couple() references public.couples(id) on delete cascade,
  added_by    uuid default public.my_member() references public.members(id) on delete set null,
  title       text not null check (length(title) between 1 and 140),
  kind        text not null default 'film' check (kind in ('film', 'series')),
  episodes    int check (episodes between 1 and 999),
  ep          int not null default 0 check (ep >= 0),
  status      text not null default 'want' check (status in ('want', 'watching', 'done')),
  likes       text[] not null default '{}',           -- слоты тех, кто хочет посмотреть: him / her
  rating      jsonb not null default '{}'::jsonb,     -- { "him": 4, "her": 5 }
  created_at  timestamptz not null default now()
);
create index if not exists watch_couple_idx on public.watch_items (couple_id, created_at);

-- Вместе: общие мечты с копилкой в BYN
create table if not exists public.goals (
  id          uuid primary key default gen_random_uuid(),
  couple_id   uuid not null default public.my_couple() references public.couples(id) on delete cascade,
  created_by  uuid default public.my_member() references public.members(id) on delete set null,
  title       text not null check (length(title) between 1 and 140),
  target      numeric(12, 2) check (target > 0),       -- пусто: мечта без копилки
  note        text check (length(note) <= 500),
  photo       text,
  done        boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists goals_couple_idx on public.goals (couple_id, created_at);

create table if not exists public.goal_deposits (
  id          uuid primary key default gen_random_uuid(),
  couple_id   uuid not null default public.my_couple() references public.couples(id) on delete cascade,
  goal_id     uuid not null references public.goals(id) on delete cascade,
  member_id   uuid not null default public.my_member() references public.members(id) on delete cascade,
  amount      numeric(12, 2) not null check (amount > 0),
  created_at  timestamptz not null default now()
);
create index if not exists deposits_goal_idx on public.goal_deposits (goal_id, created_at);

-- ---------------------------------------------------------------- RLS

alter table public.wishes            enable row level security;
alter table public.wish_reservations enable row level security;
alter table public.watch_items       enable row level security;
alter table public.goals             enable row level security;
alter table public.goal_deposits     enable row level security;

drop policy if exists wishes_select on public.wishes;
drop policy if exists wishes_insert on public.wishes;
drop policy if exists wishes_update on public.wishes;
drop policy if exists wishes_delete on public.wishes;
create policy wishes_select on public.wishes for select to authenticated using (couple_id = public.my_couple());
create policy wishes_insert on public.wishes for insert to authenticated
  with check (couple_id = public.my_couple() and owner_id = public.my_member());
-- Менять может пара: владелец правит желание, даритель отмечает «Подарено»
create policy wishes_update on public.wishes for update to authenticated
  using (couple_id = public.my_couple()) with check (couple_id = public.my_couple());
create policy wishes_delete on public.wishes for delete to authenticated
  using (couple_id = public.my_couple() and owner_id = public.my_member());
revoke update on public.wishes from authenticated;
grant update (title, price, link, photo, want, note, gifted, gifted_at) on public.wishes to authenticated;

drop policy if exists res_all on public.wish_reservations;
create policy res_all on public.wish_reservations for all to authenticated
  using (giver_id = public.my_member())
  with check (
    giver_id = public.my_member() and couple_id = public.my_couple()
    and exists (select 1 from public.wishes w
                where w.id = wish_id and w.couple_id = public.my_couple() and w.owner_id <> public.my_member())
  );

drop policy if exists watch_all on public.watch_items;
create policy watch_all on public.watch_items for all to authenticated
  using (couple_id = public.my_couple()) with check (couple_id = public.my_couple());

drop policy if exists goals_all on public.goals;
create policy goals_all on public.goals for all to authenticated
  using (couple_id = public.my_couple()) with check (couple_id = public.my_couple());

drop policy if exists deposits_select on public.goal_deposits;
drop policy if exists deposits_insert on public.goal_deposits;
drop policy if exists deposits_delete on public.goal_deposits;
create policy deposits_select on public.goal_deposits for select to authenticated using (couple_id = public.my_couple());
create policy deposits_insert on public.goal_deposits for insert to authenticated
  with check (couple_id = public.my_couple() and member_id = public.my_member()
              and exists (select 1 from public.goals g where g.id = goal_id and g.couple_id = public.my_couple()));
create policy deposits_delete on public.goal_deposits for delete to authenticated
  using (couple_id = public.my_couple() and member_id = public.my_member());

-- ---------------------------------------------------------------- уведомления партнёру

create or replace function public.wl_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare actor public.members; partner public.members; msg text; g public.goals; total numeric;
begin
  select * into actor from public.members where user_id = auth.uid();
  if actor.id is null then return new; end if;
  select * into partner from public.members where couple_id = new.couple_id and id <> actor.id;
  if partner.id is null then return new; end if;

  if tg_table_name = 'wishes' and tg_op = 'INSERT' then
    msg := actor.name || ' добавил(а) желание: ' || new.title;
  elsif tg_table_name = 'watch_items' and tg_op = 'INSERT' then
    msg := actor.name || ' предлагает посмотреть: ' || new.title;
  elsif tg_table_name = 'watch_items' and new.status = 'done' and old.status <> 'done'
        and not (new.rating ? partner.slot) then
    msg := actor.name || ' отметил(а) «' || new.title || '» как просмотренное. Поставьте оценку в приложении';
  elsif tg_table_name = 'goals' and tg_op = 'INSERT' then
    msg := actor.name || ' добавил(а) общую мечту: ' || new.title;
  elsif tg_table_name = 'goal_deposits' then
    select * into g from public.goals where id = new.goal_id;
    select coalesce(sum(amount), 0) into total from public.goal_deposits where goal_id = new.goal_id;
    msg := actor.name || ' отложил(а) ' || trim(to_char(new.amount, 'FM999G999G990D00')) || ' BYN на «' || g.title || '»'
        || case when g.target is not null then ' (' || trim(to_char(total, 'FM999G999G990')) || ' из ' || trim(to_char(g.target, 'FM999G999G990')) || ')' else '' end;
  end if;

  if msg is not null then
    insert into public.outbox (tg_id, text) values (partner.tg_id, msg);
  end if;
  return new;
end $$;

drop trigger if exists wishes_notify on public.wishes;
create trigger wishes_notify after insert on public.wishes for each row execute function public.wl_notify();
drop trigger if exists watch_notify on public.watch_items;
create trigger watch_notify after insert or update on public.watch_items for each row execute function public.wl_notify();
drop trigger if exists goals_notify on public.goals;
create trigger goals_notify after insert on public.goals for each row execute function public.wl_notify();
drop trigger if exists deposits_notify on public.goal_deposits;
create trigger deposits_notify after insert on public.goal_deposits for each row execute function public.wl_notify();

-- ---------------------------------------------------------------- фото (Supabase Storage)
-- Закрытое хранилище: каждая пара видит только свою папку <couple_id>/.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('wishes', 'wishes', false, 3145728, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists wishes_photos_select on storage.objects;
drop policy if exists wishes_photos_insert on storage.objects;
drop policy if exists wishes_photos_delete on storage.objects;
create policy wishes_photos_select on storage.objects for select to authenticated
  using (bucket_id = 'wishes' and (storage.foldername(name))[1] = public.my_couple()::text);
create policy wishes_photos_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'wishes' and (storage.foldername(name))[1] = public.my_couple()::text);
create policy wishes_photos_delete on storage.objects for delete to authenticated
  using (bucket_id = 'wishes' and (storage.foldername(name))[1] = public.my_couple()::text);

-- ---------------------------------------------------------------- realtime
-- wish_reservations сюда не добавляем: брони видит только даритель.

do $$
declare t text;
begin
  foreach t in array array['wishes', 'watch_items', 'goals', 'goal_deposits'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
