-- 修繕と販売可否の連動
--   ・未完了の修繕がある客室を「販売停止」にする。修繕が完了すると自動で販売再開
--   ・どの修繕で止めるかは「販売停止ルール」（管理画面）で調整する
--       1) 箇所ルール：エアコン・浴室など、指定した箇所の修繕は自動で販売停止
--       2) 遅れルール：対応予定日から N 日以上たった未完了の修繕は、箇所に関係なく販売停止（空欄なら使わない）
--   ・案件ごとに「自動（ルールどおり）／販売停止にする／販売は止めない」を選べる（報告時は誰でも、報告後の変更は本社管理者のみ）
--   ・修繕以外の理由（臭い・内装工事など）は、客室ごとの「手動停止」で止める
-- 20261118000000 の後に実行する前提

-- ───────────── 販売停止ルール（全店共通・1行だけ） ─────────────
create table public.sale_settings (
  id integer primary key default 1 check (id = 1),
  stop_spots text[] not null default array['エアコン', '浴室', 'トイレ', '洗面台', '玄関ドア・鍵', 'ベッド'],
  overdue_days integer check (overdue_days is null or overdue_days between 0 and 365),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.profiles(id) on delete set null
);
alter table public.sale_settings enable row level security;
insert into public.sale_settings (id) values (1) on conflict (id) do nothing;

create policy sale_settings_select on public.sale_settings for select to authenticated
  using ((select private.is_active()));
create policy sale_settings_admin_update on public.sale_settings for update to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));

create or replace function private.touch_sale_settings() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.id := 1; new.updated_at := now(); new.updated_by := auth.uid();
  return new;
end $$;
create trigger sale_settings_touch before update on public.sale_settings
  for each row execute function private.touch_sale_settings();

-- ───────────── 案件ごとの販売への影響 ─────────────
alter table public.repairs
  add column if not exists sale_block text not null default 'auto' check (sale_block in ('auto', 'stop', 'ok')),
  add column if not exists sale_block_by uuid references public.profiles(id) on delete set null,
  add column if not exists sale_block_at timestamptz;
create index if not exists repairs_sale_block_by_idx on public.repairs (sale_block_by);

-- 報告後に変えられるのは本社管理者のみ。変更した人と日時を自動で記録
create or replace function private.guard_repair_sale() returns trigger
language plpgsql set search_path = '' as $$
begin
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and new.sale_block is distinct from old.sale_block and not private.is_admin() then
    new.sale_block := old.sale_block;
  end if;
  if tg_op = 'INSERT' or new.sale_block is distinct from old.sale_block then
    new.sale_block_by := auth.uid(); new.sale_block_at := now();
  else
    new.sale_block_by := old.sale_block_by; new.sale_block_at := old.sale_block_at;
  end if;
  return new;
end $$;
create trigger repairs_sale_guard before insert or update on public.repairs
  for each row execute function private.guard_repair_sale();

-- ───────────── 客室の手動停止（修繕以外の理由） ─────────────
create table public.room_sale_blocks (
  store_id text not null references public.stores(id) on delete cascade,
  room text not null,
  reason text not null default '',
  until_date date,                       -- この日まで停止（空欄なら解除するまで）
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (store_id, room)
);
alter table public.room_sale_blocks enable row level security;
create index room_sale_blocks_created_by_idx on public.room_sale_blocks (created_by);
create policy room_sale_blocks_select on public.room_sale_blocks for select to authenticated
  using ((select private.can_access_store(store_id)));
create policy room_sale_blocks_insert on public.room_sale_blocks for insert to authenticated
  with check ((select private.can_access_store(store_id)));
create policy room_sale_blocks_update on public.room_sale_blocks for update to authenticated
  using ((select private.can_access_store(store_id))) with check ((select private.can_access_store(store_id)));
create policy room_sale_blocks_delete on public.room_sale_blocks for delete to authenticated
  using ((select private.can_access_store(store_id)));

create or replace function private.touch_room_sale_block() returns trigger
language plpgsql set search_path = '' as $$
begin
  if auth.uid() is not null then new.created_by := auth.uid(); end if;
  new.created_at := now();
  return new;
end $$;
create trigger room_sale_blocks_touch before insert or update on public.room_sale_blocks
  for each row execute function private.touch_room_sale_block();

-- ───────────── 販売停止中の客室（アプリ・外部連携の両方で使う） ─────────────
-- 1つの客室に理由が複数あれば複数行。security_invoker なので、見られる店舗の分だけ返る
create or replace view public.room_sale_stops with (security_invoker = true) as
with s as (select stop_spots, overdue_days from public.sale_settings where id = 1),
     today as (select (now() at time zone 'Asia/Tokyo')::date as d)
select r.store_id, r.location as room, 'repair'::text as source, r.id as repair_id, r.spot as detail,
       case when r.sale_block = 'stop' then 'manual_case'
            when r.spot = any (s.stop_spots) then 'spot_rule'
            else 'overdue_rule' end as rule,
       r.reported_at as since, null::date as until_date,
       case when r.sale_block = 'stop' then r.sale_block_by else r.reported_by end as by_user
from public.repairs r cross join s cross join today
where r.location_type = 'room' and r.completed_at is null and r.sale_block <> 'ok'
  and (r.sale_block = 'stop'
       or r.spot = any (s.stop_spots)
       or (s.overdue_days is not null and r.scheduled_date is not null and today.d - r.scheduled_date >= s.overdue_days))
union all
select b.store_id, b.room, 'manual'::text, null::uuid, b.reason, 'manual_room'::text, b.created_at, b.until_date, b.created_by
from public.room_sale_blocks b cross join today
where b.until_date is null or b.until_date >= today.d;

grant select on public.room_sale_stops to authenticated;
