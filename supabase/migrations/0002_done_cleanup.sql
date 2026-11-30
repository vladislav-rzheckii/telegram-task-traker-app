-- Самоочистка: выполненные задачи удаляются через 10 дней после выполнения.

alter table public.tasks add column if not exists done_at timestamptz;

-- Уже выполненным задачам ставим дату по последнему изменению
update public.tasks set done_at = updated_at where done and done_at is null;

-- Дата выполнения проставляется автоматически
create or replace function public.touch_task() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  if tg_op = 'UPDATE' then
    if new.due_date is distinct from old.due_date or new.due_time is distinct from old.due_time then
      new.reminded_at := null;   -- новый срок — напоминание нужно отправить заново
    end if;
    if new.done and not old.done then
      new.done_at := now();
    elsif not new.done then
      new.done_at := null;
    end if;
  else
    new.done_at := case when new.done then now() else null end;
  end if;
  return new;
end $$;
drop trigger if exists tasks_touch_ins on public.tasks;
create trigger tasks_touch_ins before insert on public.tasks for each row execute function public.touch_task();

create or replace function public.cleanup_done_tasks() returns void language sql security definer set search_path = public as $$
  delete from public.tasks where done and done_at < now() - interval '10 days';
$$;
revoke all on function public.cleanup_done_tasks() from public, anon, authenticated;

select cron.schedule('nashi-dela-cleanup-done', '10 3 * * *', $$ select public.cleanup_done_tasks(); $$);
