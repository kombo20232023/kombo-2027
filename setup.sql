-- ============================================================
-- KOMBO 2027 新年刮刮樂登記網站  資料庫設定  v1.0.0
-- 用法：Supabase → SQL Editor → 整份貼上 → Run（重複執行不會清掉資料）
-- ============================================================

create table if not exists public.settings (
  id             int primary key default 1 check (id = 1),
  open_at        timestamptz not null default '2027-01-06 00:00:00+08',
  close_at       timestamptz not null default '2027-01-21 00:00:00+08',  -- 1/20 23:59 結束
  fill_deadline  timestamptz not null default '2027-01-23 00:00:00+08',  -- 1/22 23:59 結束
  main_quota     int not null default 88  check (main_quota between 1 and 5000),
  total_cap      int not null default 110 check (total_cap between 1 and 5000),
  rehearsal_key  text not null default replace(gen_random_uuid()::text, '-', '')
);
insert into public.settings (id) values (1) on conflict do nothing;

create table if not exists public.entries (
  id              uuid primary key default gen_random_uuid(),
  is_test         boolean not null default false,
  seq             int not null,
  reg_name        text not null,
  name_key        text not null,
  reg_phone       text not null,
  rcpt_name       text,
  rcpt_phone      text,
  address         text,
  platform        text check (platform in ('LINE','IG','FB','Threads')),
  handle          text,
  purchase_status text check (purchase_status in ('received','paid','preorder')),
  status          text not null default 'pending'
                  check (status in ('pending','waiting','verified','sent','cancelled')),
  note            text not null default '',
  source          text not null default 'web' check (source in ('web','admin')),
  request_id      uuid,
  agreed_at       timestamptz,
  created_at      timestamptz not null default clock_timestamp(),
  filled_at       timestamptz,
  unique (is_test, seq),
  unique (is_test, name_key, reg_phone),
  unique (request_id)
);

create table if not exists public.admins (user_id uuid primary key);

-- 資料表全部上鎖，只能透過下面的函式存取
alter table public.settings enable row level security;
alter table public.entries  enable row level security;
alter table public.admins   enable row level security;
revoke all on public.settings, public.entries, public.admins from public, anon, authenticated;

-- ---------- 內部小工具 ----------
create or replace function public.k_name_key(t text) returns text
language sql immutable set search_path = '' as
$$ select lower(regexp_replace(coalesce(t,''), '[[:space:]　]+', '', 'g')) $$;

create or replace function public.k_mask(t text) returns text
language sql immutable set search_path = '' as $$
  select case when char_length(t) <= 1 then t || '○'
              when char_length(t) = 2 then left(t,1) || '○'
              else left(t,1) || repeat('○', least(char_length(t)-2, 4)) || right(t,1) end $$;

create or replace function public.k_is_test(p_key text) returns boolean
language sql stable security definer set search_path = '' as
$$ select p_key is not null and exists (select 1 from public.settings where rehearsal_key = p_key) $$;

-- 目前排名：取消的人不算，後面自動往前遞補
create or replace function public.k_position(p_id uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'seq', e.seq,
    'kind', case when e.status = 'cancelled' then 'cancelled'
                 when p.pos <= s.main_quota then 'main' else 'wait' end,
    'wait_no', case when e.status <> 'cancelled' and p.pos > s.main_quota then p.pos - s.main_quota end,
    'promoted', e.status <> 'cancelled' and p.pos <= s.main_quota and e.seq > s.main_quota,
    'filled', e.filled_at is not null,
    'masked', public.k_mask(e.reg_name))
  from public.entries e cross join public.settings s
  cross join lateral (select count(*)::int as pos from public.entries x
     where x.is_test = e.is_test and x.status <> 'cancelled' and x.seq <= e.seq) p
  where e.id = p_id $$;

-- ---------- 客人端 ----------
create or replace function public.get_state(p_key text default null) returns jsonb
language sql volatile security definer set search_path = '' as $$
  select jsonb_build_object(
    'now', clock_timestamp(), 'open_at', s.open_at, 'close_at', s.close_at,
    'fill_deadline', s.fill_deadline, 'main_quota', s.main_quota, 'total_cap', s.total_cap,
    'count', (select count(*) from public.entries e where e.is_test = public.k_is_test(p_key)),
    'test', public.k_is_test(p_key))
  from public.settings s $$;

create or replace function public.register_entry(
  p_name text, p_phone text, p_age boolean, p_privacy boolean,
  p_request uuid, p_key text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.settings; v_test boolean; v_key text; v_id uuid; v_n int; v_seq int;
begin
  v_key := public.k_name_key(p_name);
  if char_length(v_key) < 2 or char_length(p_name) > 30 then
    return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if p_phone is null or p_phone !~ '^09[0-9]{8}$' then
    return jsonb_build_object('ok', false, 'code', 'bad_phone'); end if;
  if p_age is not true or p_privacy is not true then
    return jsonb_build_object('ok', false, 'code', 'need_agree'); end if;
  if p_request is null then return jsonb_build_object('ok', false, 'code', 'bad_request'); end if;

  v_test := public.k_is_test(p_key);
  -- 排隊：一次只處理一位，順位不會重號、不會超收
  select * into s from public.settings where id = 1 for update;

  -- 網路不穩重送同一筆時，回傳原本的順位
  select id into v_id from public.entries
   where request_id = p_request and name_key = v_key and reg_phone = p_phone and is_test = v_test;
  if v_id is not null then
    return jsonb_build_object('ok', true) || public.k_position(v_id); end if;

  if not v_test then
    if clock_timestamp() < s.open_at then
      return jsonb_build_object('ok', false, 'code', 'not_open'); end if;
    if clock_timestamp() >= s.close_at then
      return jsonb_build_object('ok', false, 'code', 'closed'); end if;
  end if;
  if exists (select 1 from public.entries
             where is_test = v_test and name_key = v_key and reg_phone = p_phone) then
    return jsonb_build_object('ok', false, 'code', 'duplicate'); end if;

  select count(*), coalesce(max(seq),0) + 1 into v_n, v_seq from public.entries where is_test = v_test;
  if v_n >= s.total_cap then return jsonb_build_object('ok', false, 'code', 'full'); end if;

  insert into public.entries (is_test, seq, reg_name, name_key, reg_phone, request_id, agreed_at)
  values (v_test, v_seq, btrim(p_name), v_key, p_phone, p_request, clock_timestamp())
  returning id into v_id;
  return jsonb_build_object('ok', true) || public.k_position(v_id);
end $$;

create or replace function public.lookup_entry(p_name text, p_phone text, p_key text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_id uuid;
begin
  select id into v_id from public.entries
   where is_test = public.k_is_test(p_key) and name_key = public.k_name_key(p_name) and reg_phone = p_phone;
  if v_id is null then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  return jsonb_build_object('ok', true) || public.k_position(v_id);
end $$;

create or replace function public.submit_details(
  p_name text, p_phone text, p_rcpt_name text, p_rcpt_phone text, p_address text,
  p_platform text, p_handle text, p_purchase text, p_key text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.settings; e public.entries; v_test boolean := public.k_is_test(p_key);
begin
  select * into s from public.settings where id = 1;
  select * into e from public.entries
   where is_test = v_test and name_key = public.k_name_key(p_name) and reg_phone = p_phone for update;
  if e.id is null then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  if e.status = 'cancelled' then return jsonb_build_object('ok', false, 'code', 'cancelled'); end if;
  if e.status = 'sent' then return jsonb_build_object('ok', false, 'code', 'sent'); end if;
  if not v_test and clock_timestamp() >= s.fill_deadline then
    return jsonb_build_object('ok', false, 'code', 'fill_closed'); end if;
  if char_length(public.k_name_key(p_rcpt_name)) < 2 or char_length(p_rcpt_name) > 30 then
    return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if p_rcpt_phone is null or p_rcpt_phone !~ '^09[0-9]{8}$' then
    return jsonb_build_object('ok', false, 'code', 'bad_phone'); end if;
  if char_length(btrim(coalesce(p_address,''))) not between 8 and 150 then
    return jsonb_build_object('ok', false, 'code', 'bad_address'); end if;
  if char_length(btrim(coalesce(p_handle,''))) not between 1 and 60 then
    return jsonb_build_object('ok', false, 'code', 'bad_handle'); end if;
  if p_platform is null or p_platform not in ('LINE','IG','FB','Threads')
     or p_purchase is null or p_purchase not in ('received','paid','preorder') then
    return jsonb_build_object('ok', false, 'code', 'bad_choice'); end if;
  update public.entries set rcpt_name = btrim(p_rcpt_name), rcpt_phone = p_rcpt_phone,
    address = btrim(p_address), platform = p_platform, handle = btrim(p_handle),
    purchase_status = p_purchase, filled_at = clock_timestamp() where id = e.id;
  return jsonb_build_object('ok', true) || public.k_position(e.id);
end $$;

-- ---------- 後台 ----------
create or replace function public.k_require_admin() returns void
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not exists (select 1 from public.admins where user_id = auth.uid()) then
    raise exception 'not_admin' using errcode = '42501'; end if;
end $$;

create or replace function public.admin_list(p_test boolean default false) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.k_require_admin();
  return jsonb_build_object('now', clock_timestamp(),
    'settings', (select to_jsonb(s) from public.settings s),
    'entries', coalesce((select jsonb_agg(
        (to_jsonb(e) - 'name_key' - 'request_id') || public.k_position(e.id) || jsonb_build_object(
          'dup_phone', exists (select 1 from public.entries x where x.is_test = e.is_test and x.id <> e.id
                               and x.status <> 'cancelled' and x.reg_phone = e.reg_phone),
          'dup_name',  exists (select 1 from public.entries x where x.is_test = e.is_test and x.id <> e.id
                               and x.status <> 'cancelled' and x.name_key = e.name_key))
        order by e.seq) from public.entries e where e.is_test = p_test), '[]'::jsonb));
end $$;

create or replace function public.admin_update(p_id uuid, p_patch jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.k_require_admin();
  update public.entries e set
    status          = coalesce(p_patch->>'status', e.status),
    note            = left(coalesce(p_patch->>'note', e.note), 500),
    rcpt_name       = case when p_patch ? 'rcpt_name'  then nullif(btrim(p_patch->>'rcpt_name'),'')  else e.rcpt_name end,
    rcpt_phone      = case when p_patch ? 'rcpt_phone' then nullif(btrim(p_patch->>'rcpt_phone'),'') else e.rcpt_phone end,
    address         = case when p_patch ? 'address'    then nullif(btrim(p_patch->>'address'),'')    else e.address end,
    platform        = case when p_patch ? 'platform'   then nullif(p_patch->>'platform','')          else e.platform end,
    handle          = case when p_patch ? 'handle'     then nullif(btrim(p_patch->>'handle'),'')     else e.handle end,
    purchase_status = case when p_patch ? 'purchase_status' then nullif(p_patch->>'purchase_status','') else e.purchase_status end
  where e.id = p_id;
  if not found then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  -- 後台補齊地址也算已填寫
  update public.entries set filled_at = clock_timestamp()
   where id = p_id and filled_at is null and address is not null;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_add(p_name text, p_phone text, p_test boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_key text := public.k_name_key(p_name);
begin
  perform public.k_require_admin();
  if char_length(v_key) < 2 or char_length(p_name) > 30 then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if p_phone is null or p_phone !~ '^09[0-9]{8}$' then return jsonb_build_object('ok', false, 'code', 'bad_phone'); end if;
  perform 1 from public.settings where id = 1 for update;
  if exists (select 1 from public.entries where is_test = p_test and name_key = v_key and reg_phone = p_phone) then
    return jsonb_build_object('ok', false, 'code', 'duplicate'); end if;
  insert into public.entries (is_test, seq, reg_name, name_key, reg_phone, source)
  values (p_test, (select coalesce(max(seq),0)+1 from public.entries where is_test = p_test),
          btrim(p_name), v_key, p_phone, 'admin') returning id into v_id;
  return jsonb_build_object('ok', true) || public.k_position(v_id);
end $$;

create or replace function public.admin_settings(
  p_open timestamptz, p_close timestamptz, p_fill timestamptz, p_cap int) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.k_require_admin();
  if p_open >= p_close or p_fill < p_close then return jsonb_build_object('ok', false, 'code', 'bad_time'); end if;
  if p_cap < (select main_quota from public.settings) or p_cap > 5000 then
    return jsonb_build_object('ok', false, 'code', 'bad_cap'); end if;
  update public.settings set open_at = p_open, close_at = p_close, fill_deadline = p_fill, total_cap = p_cap where id = 1;
  return jsonb_build_object('ok', true);
end $$;

-- 只會清掉「預演」資料，永遠碰不到正式登記
create or replace function public.admin_clear_test() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.k_require_admin();
  delete from public.entries where is_test; get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'deleted', n);
end $$;

-- 客人要求刪除個資：保留順位、清空個資並取消
create or replace function public.admin_erase(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform public.k_require_admin();
  update public.entries set status = 'cancelled', reg_name = '（已刪除）', name_key = 'erased:' || id,
    reg_phone = '', rcpt_name = null, rcpt_phone = null, address = null, handle = null, platform = null,
    purchase_status = null, note = '', request_id = null where id = p_id;
  return jsonb_build_object('ok', found);
end $$;

-- ---------- 權限：先全部收回，再逐一開放 ----------
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.get_state(text),
  public.register_entry(text,text,boolean,boolean,uuid,text),
  public.lookup_entry(text,text,text),
  public.submit_details(text,text,text,text,text,text,text,text,text) to anon, authenticated;
grant execute on function
  public.admin_list(boolean), public.admin_update(uuid,jsonb), public.admin_add(text,text,boolean),
  public.admin_settings(timestamptz,timestamptz,timestamptz,int),
  public.admin_clear_test(), public.admin_erase(uuid) to authenticated;

notify pgrst, 'reload schema';
