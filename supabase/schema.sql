-- =====================================================================
-- XÌ DÁCH - Schema Supabase (chạy toàn bộ file này trong SQL Editor)
-- Quy ước tiền: amount > 0 = người chơi (tụ con) thắng cái; amount < 0 = tụ con nợ cái.
-- =====================================================================

create table if not exists profiles(
  id uuid primary key references auth.users on delete cascade,
  display_name text not null,
  avatar text not null default '🤡',
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists config(
  id int primary key default 1 check (id = 1),
  stake bigint not null default 10000,        -- tiền mỗi lượt (VND)
  mult_xibang int not null default 3,         -- hệ số Xì bàng
  mult_xidach int not null default 2,         -- hệ số Xì dách
  mult_ngulinh int not null default 2         -- hệ số Ngũ linh
);
insert into config default values on conflict do nothing;

-- phase: lobby | playing | dealer | finished
create table if not exists room(
  id int primary key default 1 check (id = 1),
  phase text not null default 'lobby',
  dealer_id uuid references profiles(id) on delete set null,
  round_no int not null default 0,
  updated_at timestamptz not null default now()
);
insert into room default values on conflict do nothing;

-- bộ bài: KHÔNG có policy nào => client không đọc được
create table if not exists deck(
  id int primary key default 1 check (id = 1),
  cards int[] not null default '{}'
);
insert into deck default values on conflict do nothing;

create table if not exists seats(
  user_id uuid primary key references profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  in_round boolean not null default false,
  status text not null default 'waiting',   -- waiting | playing | stayed | bust
  card_count int not null default 0,
  result text,                              -- win | lose | push | dealer
  amount bigint
);

-- bài trên tay: lá = 0..51, rank = c % 13 (0=A,1=2,...,9=10,10=J,11=Q,12=K), suit = c / 13
create table if not exists hands(
  user_id uuid primary key references profiles(id) on delete cascade,
  cards int[] not null default '{}'
);

create table if not exists ledger(
  id bigserial primary key,
  round_no int not null,
  dealer_id uuid not null references profiles(id),
  player_id uuid not null references profiles(id),
  amount bigint not null,
  result text not null,
  player_hand text,
  dealer_hand text,
  created_at timestamptz not null default now()
);
create index if not exists ledger_round_idx on ledger(round_no desc);

-- Số dư theo từng cặp: net > 0 => "other" nợ "user"; net < 0 => "user" nợ "other"
create or replace view pair_balances with (security_invoker = true) as
  select user_id, other_id, sum(net)::bigint as net from (
    select player_id as user_id, dealer_id as other_id, sum(amount) as net from ledger group by 1,2
    union all
    select dealer_id, player_id, -sum(amount) from ledger group by 1,2
  ) t group by user_id, other_id;

create or replace view dealer_revenue with (security_invoker = true) as
  select dealer_id as user_id, (-sum(amount))::bigint as revenue, count(distinct round_no)::int as rounds
  from ledger group by dealer_id;

-- ---------------------------------------------------------------------
-- Tự tạo profile khi admin tạo user trong Authentication
-- (đặt tên hiển thị: user_metadata {"display_name":"Tèo"})
-- ---------------------------------------------------------------------
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data->>'display_name', split_part(new.email,'@',1)))
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

-- ---------------------------------------------------------------------
-- Hàm tính bài
-- ---------------------------------------------------------------------
create or replace function hand_info(c int[], out htype text, out total int, out score int, out mult int)
language plpgsql stable as $$
declare
  v_cfg config%rowtype; n int; aces int := 0; base int := 0; x int; r int; g int;
  sums int[]; ns int[]; s int; best int;
begin
  select * into v_cfg from config;
  c := coalesce(c, '{}');
  n := coalesce(array_length(c,1), 0);
  foreach x in array c loop
    r := x % 13;
    if r = 0 then aces := aces + 1; else base := base + least(r + 1, 10); end if;
  end loop;
  if n = 2 and aces = 2 then htype:='xibang'; total:=22; score:=1000; mult:=v_cfg.mult_xibang; return; end if;
  if n = 2 and aces = 1 and base = 10 then htype:='xidach'; total:=21; score:=900; mult:=v_cfg.mult_xidach; return; end if;
  sums := array[base];
  for g in 1..aces loop
    ns := '{}';
    foreach s in array sums loop ns := ns || array[s+1, s+10, s+11]; end loop;
    sums := ns;
  end loop;
  foreach s in array sums loop
    if s <= 21 and (best is null or s > best) then best := s; end if;
  end loop;
  if best is null then
    select min(v) into total from unnest(sums) v;
    htype:='bust'; score:=0; mult:=1; return;
  end if;
  total := best;
  if n >= 5 then htype:='ngulinh'; score:=800+(22-total); mult:=v_cfg.mult_ngulinh;
  elsif total < 16 then htype:='low'; score:=-1; mult:=1;
  else htype:='normal'; score:=total; mult:=1; end if;
end $$;

create or replace function hand_label(t text, tot int) returns text language sql immutable as $$
  select case t when 'xibang' then 'Xì bàng' when 'xidach' then 'Xì dách'
    when 'ngulinh' then 'Ngũ linh ' || tot when 'bust' then 'Quắc ' || tot else tot::text end $$;

create or replace function is_admin(u uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = u), false) $$;

-- ---------------------------------------------------------------------
-- Hàm nội bộ (client không gọi được)
-- ---------------------------------------------------------------------
create or replace function _draw(p_uid uuid) returns int
language plpgsql security definer set search_path = public as $$
declare d int[]; x int; n int;
begin
  select cards into d from deck where id = 1 for update;
  n := coalesce(array_length(d,1), 0);
  if n = 0 then raise exception 'Hết bài'; end if;
  x := d[n];
  update deck set cards = d[1:n-1] where id = 1;
  update hands set cards = cards || x where user_id = p_uid;
  update seats set card_count = card_count + 1 where user_id = p_uid;
  return x;
end $$;

create or replace function _advance() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room;
  if v_room.phase = 'playing' and not exists (
    select 1 from seats where in_round and status = 'playing' and user_id <> v_room.dealer_id
  ) then
    update room set phase = 'dealer', updated_at = now();
  end if;
end $$;

create or replace function _settle() returns void
language plpgsql security definer set search_path = public as $$
declare
  v_room room%rowtype; v_stake bigint; v_dc int[]; v_dh record; v_ph record; s record;
  v_res text; v_amt bigint; v_sum bigint := 0;
begin
  select * into v_room from room;
  select stake into v_stake from config;
  select cards into v_dc from hands where user_id = v_room.dealer_id;
  select * into v_dh from hand_info(v_dc);
  for s in select se.user_id, h.cards from seats se join hands h on h.user_id = se.user_id
           where se.in_round and se.user_id <> v_room.dealer_id loop
    select * into v_ph from hand_info(s.cards);
    if v_ph.score = v_dh.score then v_res := 'push'; v_amt := 0;
    elsif v_ph.score > v_dh.score then v_res := 'win'; v_amt := v_stake * v_ph.mult;
    else v_res := 'lose'; v_amt := -v_stake * v_dh.mult; end if;
    insert into ledger(round_no, dealer_id, player_id, amount, result, player_hand, dealer_hand)
      values (v_room.round_no, v_room.dealer_id, s.user_id, v_amt, v_res,
              hand_label(v_ph.htype, v_ph.total), hand_label(v_dh.htype, v_dh.total));
    update seats set result = v_res, amount = v_amt where user_id = s.user_id;
    v_sum := v_sum - v_amt;
  end loop;
  update seats set result = 'dealer', amount = v_sum where user_id = v_room.dealer_id;
  update room set phase = 'finished', updated_at = now();
end $$;

-- ---------------------------------------------------------------------
-- Hàm gọi từ client
-- ---------------------------------------------------------------------
create or replace function set_avatar(p_avatar text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_avatar is null or char_length(p_avatar) > 16 then raise exception 'Avatar không hợp lệ'; end if;
  update profiles set avatar = p_avatar where id = auth.uid();
end $$;

create or replace function join_room() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not exists (select 1 from profiles where id = v_uid) then raise exception 'Tài khoản chưa có hồ sơ'; end if;
  insert into seats(user_id) values (v_uid) on conflict do nothing;
  insert into hands(user_id) values (v_uid) on conflict do nothing;
  if v_room.dealer_id is null then update room set dealer_id = v_uid, updated_at = now(); end if;
end $$;

create or replace function leave_room() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_next uuid;
begin
  select * into v_room from room for update;
  if v_room.phase in ('playing','dealer') and exists (select 1 from seats where user_id = v_uid and in_round) then
    raise exception 'Đang giữa ván, chưa thể rời bàn';
  end if;
  delete from seats where user_id = v_uid;
  update hands set cards = '{}' where user_id = v_uid;
  if v_room.dealer_id = v_uid then
    select user_id into v_next from seats order by joined_at limit 1;
    update room set dealer_id = v_next, updated_at = now();
  end if;
  if not exists (select 1 from seats) then
    update room set phase = 'lobby', updated_at = now();
  end if;
end $$;

create or replace function set_dealer(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái hoặc admin được chuyển cái'; end if;
  if v_room.phase not in ('lobby','finished') then raise exception 'Chỉ chuyển cái khi chưa chia bài'; end if;
  if not exists (select 1 from seats where user_id = p_uid) then raise exception 'Người này chưa ngồi bàn'; end if;
  update room set dealer_id = p_uid, updated_at = now();
end $$;

create or replace function start_round() returns void
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_room room%rowtype; d int[]; c int[]; n int; s record; v_info record; v_dc int[];
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái mới được chia bài'; end if;
  if v_room.phase not in ('lobby','finished') then raise exception 'Ván đang diễn ra'; end if;
  select count(*) into n from seats;
  if n < 2 then raise exception 'Cần ít nhất 2 người trên bàn'; end if;
  if not exists (select 1 from seats where user_id = v_room.dealer_id) then raise exception 'Nhà cái chưa ngồi bàn'; end if;
  select array_agg(g order by random()) into d from generate_series(0,51) g;
  for s in select user_id from seats loop
    n := array_length(d,1);
    c := array[d[n], d[n-1]];
    d := d[1:n-2];
    update hands set cards = c where user_id = s.user_id;
    update seats set in_round = true, status = 'playing', card_count = 2, result = null, amount = null
      where user_id = s.user_id;
  end loop;
  update deck set cards = d where id = 1;
  update room set phase = 'playing', round_no = round_no + 1, updated_at = now();
  -- bài đặc biệt
  select cards into v_dc from hands where user_id = v_room.dealer_id;
  select * into v_info from hand_info(v_dc);
  if v_info.htype in ('xibang','xidach') then
    perform _settle(); return;
  end if;
  for s in select se.user_id, h.cards from seats se join hands h on h.user_id = se.user_id
           where se.in_round and se.user_id <> v_room.dealer_id loop
    select * into v_info from hand_info(s.cards);
    if v_info.htype in ('xibang','xidach') then
      update seats set status = 'stayed' where user_id = s.user_id;
    end if;
  end loop;
  perform _advance();
end $$;

create or replace function player_hit() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_seat seats%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  select * into v_seat from seats where user_id = v_uid;
  if v_room.phase <> 'playing' or v_seat.user_id is null or not v_seat.in_round
     or v_seat.status <> 'playing' or v_uid = v_room.dealer_id then
    raise exception 'Chưa đến lượt bạn';
  end if;
  perform _draw(v_uid);
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'bust' then update seats set status = 'bust' where user_id = v_uid;
  elsif array_length(v_cards,1) >= 5 then update seats set status = 'stayed' where user_id = v_uid;
  end if;
  perform _advance();
end $$;

create or replace function player_stay() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_seat seats%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  select * into v_seat from seats where user_id = v_uid;
  if v_room.phase <> 'playing' or v_seat.user_id is null or not v_seat.in_round
     or v_seat.status <> 'playing' or v_uid = v_room.dealer_id then
    raise exception 'Chưa đến lượt bạn';
  end if;
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype in ('low','bust') then raise exception 'Cần ít nhất 16 điểm mới được dằn'; end if;
  update seats set status = 'stayed' where user_id = v_uid;
  perform _advance();
end $$;

create or replace function dealer_hit() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  if v_room.phase <> 'dealer' or v_uid <> v_room.dealer_id then raise exception 'Chưa đến lượt nhà cái'; end if;
  perform _draw(v_uid);
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'bust' or array_length(v_cards,1) >= 5 then perform _settle(); end if;
end $$;

create or replace function dealer_check() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  if v_room.phase <> 'dealer' or v_uid <> v_room.dealer_id then raise exception 'Chưa đến lượt nhà cái'; end if;
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'low' then raise exception 'Nhà cái cần ít nhất 16 điểm để xét bài'; end if;
  perform _settle();
end $$;

-- Huỷ ván đang chơi (không ghi sổ)
create or replace function reset_round() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái hoặc admin được huỷ ván'; end if;
  update seats set in_round = false, status = 'waiting', card_count = 0, result = null, amount = null;
  update hands set cards = '{}';
  update room set phase = 'lobby', updated_at = now();
end $$;

-- ---------------------------------------------------------------------
-- Phân quyền: client chỉ ĐỌC, mọi thay đổi đi qua các hàm ở trên
-- ---------------------------------------------------------------------
alter table profiles enable row level security;
alter table config   enable row level security;
alter table room     enable row level security;
alter table deck     enable row level security;
alter table seats    enable row level security;
alter table hands    enable row level security;
alter table ledger   enable row level security;

drop policy if exists p_profiles on profiles; create policy p_profiles on profiles for select to authenticated using (true);
drop policy if exists p_config on config;     create policy p_config   on config   for select to authenticated using (true);
drop policy if exists p_room on room;         create policy p_room     on room     for select to authenticated using (true);
drop policy if exists p_seats on seats;       create policy p_seats    on seats    for select to authenticated using (true);
drop policy if exists p_ledger on ledger;     create policy p_ledger   on ledger   for select to authenticated using (true);
drop policy if exists p_hands on hands;
create policy p_hands on hands for select to authenticated
  using (user_id = auth.uid() or exists (select 1 from room where phase = 'finished'));

revoke all on all tables in schema public from anon, authenticated;
grant select on profiles, config, room, seats, hands, ledger, pair_balances, dealer_revenue to authenticated;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in
           ('set_avatar','join_room','leave_room','set_dealer','start_round','player_hit','player_stay',
            'dealer_hit','dealer_check','reset_round','_draw','_advance','_settle','handle_new_user','is_admin') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname in ('set_avatar','join_room','leave_room','set_dealer','start_round','player_hit',
                     'player_stay','dealer_hit','dealer_check','reset_round') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

-- Realtime
do $$ begin
  begin alter publication supabase_realtime add table room;   exception when others then null; end;
  begin alter publication supabase_realtime add table seats;  exception when others then null; end;
  begin alter publication supabase_realtime add table hands;  exception when others then null; end;
  begin alter publication supabase_realtime add table ledger; exception when others then null; end;
  begin alter publication supabase_realtime add table profiles; exception when others then null; end;
end $$;

-- Cấp quyền admin cho 1 tài khoản (sửa email rồi chạy):
-- update profiles set is_admin = true where id = (select id from auth.users where email = 'admin@example.com');
