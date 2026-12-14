-- ============================================================================
-- NEON LOTUS TW — 專屬優惠碼系統
-- File:    migrations/20261214_coupons.sql
-- Date:    2026-12-14
-- Purpose: 新增可自訂的優惠碼(固定金額/百分比)+ 訂單欄位 + 安全驗證 RPC
--
-- 設計重點:
--   - coupons 表完全不開放 anon/authenticated SELECT(有心人用 anon key 撈不走)
--   - 前台只能透過 validate_coupon() RPC 驗證,回傳「有效/折抵額/錯誤原因」
--   - 只有 ADMIN_EMAILS 白名單裡的 email 能 INSERT/UPDATE/DELETE
--   - 跟特價品(is_promo)互斥:套 coupon 時 cart 原價計算、不吃任何會員折扣
--
-- 套用方式:
--   Supabase Dashboard → SQL Editor → 貼下面所有內容 → Run
--
-- Rollback:
--   drop function if exists validate_coupon(text, numeric);
--   drop function if exists apply_coupon_to_order(text, text, numeric);
--   alter table orders drop column if exists coupon_code;
--   alter table orders drop column if exists coupon_discount_amount;
--   drop table if exists coupons;
-- ============================================================================

-- ─── 1. coupons 表 ──────────────────────────────────────────────────────────
create table if not exists coupons (
  code text primary key,                      -- 優惠碼本身,存全大寫(前台 upper 後比對)
  description text,                           -- admin 備註(「黑五檔」「IG 粉絲專屬」...)
  discount_type text not null check (discount_type in ('fixed', 'percent')),
  discount_value numeric not null check (discount_value > 0),
                                              -- fixed: NT$ 數字(如 200)
                                              -- percent: 0-1 之間(0.85 = 85 折 = 折 15%)
  min_order_amount numeric not null default 0,
                                              -- 最低消費門檻(NT$);0 代表無限制
  valid_from timestamptz,                     -- null = 立即生效
  valid_until timestamptz,                    -- null = 永久有效
  is_active boolean not null default true,    -- 手動停用開關(軟刪除)
  times_used integer not null default 0,      -- 已被使用次數(每筆訂單 +1)
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint coupons_percent_range
    check (discount_type <> 'percent' or (discount_value > 0 and discount_value < 1))
);

comment on table coupons is '專屬優惠碼主表,僅 admin 可寫入,前台透過 validate_coupon() RPC 驗證';

-- 常用查詢索引
create index if not exists idx_coupons_active_dates
  on coupons (is_active, valid_from, valid_until)
  where is_active = true;

-- ─── 2. orders 表新增 2 個欄位 ──────────────────────────────────────────────
alter table orders add column if not exists coupon_code text;
alter table orders add column if not exists coupon_discount_amount numeric not null default 0;

-- 外鍵 (coupon 被刪也不影響歷史訂單)
do $$
begin
  if not exists (
    select 1 from information_schema.table_constraints
    where constraint_name = 'orders_coupon_code_fkey' and table_name = 'orders'
  ) then
    alter table orders
      add constraint orders_coupon_code_fkey
      foreign key (coupon_code) references coupons(code)
      on delete set null;
  end if;
end $$;

create index if not exists idx_orders_coupon_code on orders (coupon_code)
  where coupon_code is not null;

-- ─── 3. RLS policies ────────────────────────────────────────────────────────
alter table coupons enable row level security;

-- (重要)故意「沒有」SELECT policy — 代表 anon / authenticated 都看不到表內容
-- admin 要看就透過 service_role(後台用 service key)或新增一條 admin-only policy

-- admin 白名單(跟 admin.html 的 ADMIN_EMAILS 要一致)
drop policy if exists "admin_select_coupons" on coupons;
create policy "admin_select_coupons" on coupons
  for select to authenticated
  using (auth.jwt() ->> 'email' = 'nhkbee184@gmail.com');

drop policy if exists "admin_insert_coupons" on coupons;
create policy "admin_insert_coupons" on coupons
  for insert to authenticated
  with check (auth.jwt() ->> 'email' = 'nhkbee184@gmail.com');

drop policy if exists "admin_update_coupons" on coupons;
create policy "admin_update_coupons" on coupons
  for update to authenticated
  using (auth.jwt() ->> 'email' = 'nhkbee184@gmail.com')
  with check (auth.jwt() ->> 'email' = 'nhkbee184@gmail.com');

drop policy if exists "admin_delete_coupons" on coupons;
create policy "admin_delete_coupons" on coupons
  for delete to authenticated
  using (auth.jwt() ->> 'email' = 'nhkbee184@gmail.com');

-- ─── 4. 前台驗證 RPC(security definer → 繞過 RLS 但只回安全資訊)──────────
drop function if exists validate_coupon(text, numeric);
create or replace function validate_coupon(
  p_code text,
  p_order_amount numeric
)
returns table (
  ok boolean,
  reason text,                -- 'ok' / 'not_found' / 'inactive' / 'not_started' / 'expired' / 'min_amount'
  discount_type text,         -- 'fixed' | 'percent' (ok=false 時為 null)
  discount_amount numeric,    -- 計算好的實際折抵 NT$(ok=false 時為 0)
  description text            -- 回給前台顯示(「黑五現折 NT$200」)
)
language plpgsql
security definer
set search_path = public
as $$
declare
  c coupons%rowtype;
  v_amount numeric := 0;
begin
  if p_code is null or length(trim(p_code)) = 0 then
    return query select false, 'not_found'::text, null::text, 0::numeric, null::text;
    return;
  end if;

  select * into c from coupons where code = upper(trim(p_code));

  if not found then
    return query select false, 'not_found'::text, null::text, 0::numeric, null::text;
    return;
  end if;

  if not c.is_active then
    return query select false, 'inactive'::text, null::text, 0::numeric, null::text;
    return;
  end if;

  if c.valid_from is not null and now() < c.valid_from then
    return query select false, 'not_started'::text, null::text, 0::numeric, null::text;
    return;
  end if;

  if c.valid_until is not null and now() > c.valid_until then
    return query select false, 'expired'::text, null::text, 0::numeric, null::text;
    return;
  end if;

  if p_order_amount < c.min_order_amount then
    return query select false, 'min_amount'::text, c.discount_type, c.min_order_amount::numeric, c.description;
    return;
  end if;

  -- 計算折抵
  if c.discount_type = 'fixed' then
    v_amount := least(c.discount_value, p_order_amount);  -- 不能折到負數
  elsif c.discount_type = 'percent' then
    -- discount_value 是 0.85 之類,折抵 = 原價 × (1 - 0.85)
    v_amount := round(p_order_amount * (1 - c.discount_value));
  end if;

  return query select true, 'ok'::text, c.discount_type, v_amount, c.description;
end;
$$;

grant execute on function validate_coupon(text, numeric) to anon, authenticated;

-- ─── 5. 下單時「記錄用過」的 RPC(atomic 遞增 times_used)──────────────────
-- 在 checkout 建單成功後呼叫一次,更新 coupon.times_used
-- 用 RPC 是為了繞過 RLS(anon 不能 UPDATE coupons)
drop function if exists increment_coupon_usage(text);
create or replace function increment_coupon_usage(p_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_code is null or length(trim(p_code)) = 0 then
    return;
  end if;
  update coupons
    set times_used = times_used + 1,
        updated_at = now()
    where code = upper(trim(p_code));
end;
$$;

grant execute on function increment_coupon_usage(text) to anon, authenticated;

-- ─── 6. updated_at 自動更新 trigger ─────────────────────────────────────────
create or replace function _coupons_touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists coupons_touch_updated_at on coupons;
create trigger coupons_touch_updated_at
  before update on coupons
  for each row
  execute function _coupons_touch_updated_at();

-- ─── 7. 驗證(dry-run,跑完這段應該全部 ok)─────────────────────────────────
-- 塞一筆測試碼
insert into coupons (code, description, discount_type, discount_value, min_order_amount)
values ('TESTFIXED200', '測試用 現折 NT$200 (min NT$1500)', 'fixed', 200, 1500)
on conflict (code) do nothing;

insert into coupons (code, description, discount_type, discount_value, valid_until)
values ('TEST15OFF', '測試用 85 折 (永久)', 'percent', 0.85, null)
on conflict (code) do nothing;

-- 驗證 RPC(以 anon 身份測應該也要能跑)
-- select * from validate_coupon('TESTFIXED200', 2000);  -- 預期 ok=t, discount=200
-- select * from validate_coupon('TESTFIXED200', 1000);  -- 預期 ok=f, reason=min_amount
-- select * from validate_coupon('TEST15OFF', 1000);     -- 預期 ok=t, discount=150
-- select * from validate_coupon('NOTEXIST', 1000);      -- 預期 ok=f, reason=not_found

-- 跑完確認沒有錯誤後,再把測試碼刪掉(或留著給自己測):
-- delete from coupons where code in ('TESTFIXED200', 'TEST15OFF');
