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
  stake bigint not null default 10000,        -- (không dùng: mỗi tụ con tự chọn mức cược trong seats.bet)
  mult_xibang int not null default 1,         -- hệ số Xì bàng (1 = thắng đúng số tiền cược)
  mult_xidach int not null default 1,         -- hệ số Xì dách
  mult_ngulinh int not null default 1         -- hệ số Ngũ linh
);
insert into config default values on conflict do nothing;

-- phase: lobby | playing | dealer | finished
create table if not exists room(
  id int primary key default 1 check (id = 1),
  phase text not null default 'lobby',
  dealer_id uuid references profiles(id) on delete set null,
  round_no int not null default 0,
  direction text not null default 'cw',     -- cw = theo chiều kim đồng hồ, ccw = ngược lại (cái chọn)
  turn_uid uuid,                            -- người đang được rút bài
  ready_open boolean not null default false, -- cái đã bấm 'Ván mới': chờ nhà con sẵn sàng
  turn_since timestamptz not null default now(), -- bắt đầu lượt hiện tại (tính giờ)
  turn_limit int not null default 60,       -- giây tối đa cho mỗi lượt rút bài
  dealer_limit int not null default 90,     -- giây tối đa cho cái ở bước xét bài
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
  bet bigint not null default 10000,         -- mức cược do tụ con chọn: 10k..50k
  ready boolean not null default false,      -- đã bấm sẵn sàng cho ván mới
  sitout boolean not null default false,     -- cái bỏ qua: nghỉ ván này
  revealed boolean not null default false,   -- đã bị cái xét => lật bài cho mọi người
  result text,                              -- win | lose | push | dealer
  amount bigint
);
alter table seats add column if not exists sitout boolean not null default false;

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

create table if not exists messages(
  id bigserial primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  body text not null,
  kind text not null default 'chat',      -- chat | nudge | bubble
  target uuid references profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);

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
declare v_room room%rowtype; v_ring uuid[]; n int; d int; k int; idx int; step int; v_next uuid;
begin
  select * into v_room from room;
  if v_room.phase <> 'playing' then return; end if;
  select array_agg(user_id order by joined_at) into v_ring from seats;
  n := array_length(v_ring, 1);
  select g.i into d from generate_subscripts(v_ring, 1) as g(i) where v_ring[g.i] = v_room.dealer_id;
  step := case when v_room.direction = 'ccw' then -1 else 1 end;
  for k in 1..n-1 loop
    idx := ((d - 1) + k * step) % n;
    if idx < 0 then idx := idx + n; end if;
    idx := idx + 1;
    if exists (select 1 from seats where user_id = v_ring[idx] and in_round and status = 'playing') then
      v_next := v_ring[idx]; exit;
    end if;
  end loop;
  if v_next is null then
    update room set phase = 'dealer', turn_uid = v_room.dealer_id, updated_at = now() where true;
    perform _check_specials();
  else
    update room set turn_uid = v_next, updated_at = now() where true;
  end if;
end $$;

-- Tụ con phải đền trong ván hiện tại (từ 28 điểm, chưa bị xử thua vì quá giờ)
create or replace function _den_players() returns uuid[]
language sql security definer set search_path = public as $$
  select coalesce(array_agg(se.user_id), '{}') from room r
    join seats se on se.in_round and se.user_id <> r.dealer_id
    join hands h on h.user_id = se.user_id
    cross join lateral hand_info(h.cards) i
   where i.htype = 'bust' and i.total >= 28
     and not exists (select 1 from ledger l where l.round_no = r.round_no and l.player_id = se.user_id and l.player_hand like 'Quá giờ%')
$$;

-- Xét bài MỘT tụ con
create or replace function _check(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_room room%rowtype; v_stake bigint; v_dc int[]; v_pc int[]; v_dh record; v_ph record;
  v_res text; v_amt bigint; v_dens uuid[]; v_nden int; v_others bigint;
begin
  select * into v_room from room;
  if exists (select 1 from seats where user_id = p_uid and result is not null) then return; end if;
  select bet into v_stake from seats where user_id = p_uid;
  select cards into v_dc from hands where user_id = v_room.dealer_id;
  select cards into v_pc from hands where user_id = p_uid;
  select * into v_dh from hand_info(v_dc);
  select * into v_ph from hand_info(v_pc);
  if v_ph.score = v_dh.score then v_res := 'push'; v_amt := 0;
  elsif v_ph.score > v_dh.score then v_res := 'win'; v_amt := v_stake * v_ph.mult;
  else v_res := 'lose'; v_amt := -v_stake * v_dh.mult; end if;
  -- đền bài: nhà con từ 28 điểm thua cược cho cái và trả mỗi nhà con không phạm đúng tiền cược của họ;
  -- nhà con không phạm được nhận (số người đền × tiền cược), thay cho kết quả với cái
  v_dens := _den_players();
  v_nden := coalesce(array_length(v_dens, 1), 0);
  if p_uid = any (v_dens) then
    select coalesce(sum(se.bet), 0) into v_others from seats se
      where se.in_round and se.user_id <> v_room.dealer_id and not (se.user_id = any (v_dens))
        and not exists (select 1 from ledger l where l.round_no = v_room.round_no and l.player_id = se.user_id and l.player_hand like 'Quá giờ%');
    v_res := 'lose'; v_amt := -(v_stake * v_dh.mult + v_others);
  elsif v_nden > 0 then v_res := 'win'; v_amt := v_stake * v_nden;
  end if;
  insert into ledger(round_no, dealer_id, player_id, amount, result, player_hand, dealer_hand)
    values (v_room.round_no, v_room.dealer_id, p_uid, v_amt, v_res,
            case when p_uid = any (v_dens) then 'Đền bài – ' else '' end || hand_label(v_ph.htype, v_ph.total)
              || case when v_nden > 0 and not (p_uid = any (v_dens)) then ' (được đền)' else '' end,
            hand_label(v_dh.htype, v_dh.total));
  update seats set result = v_res, amount = v_amt, revealed = true where user_id = p_uid;
  update seats set revealed = true where user_id = v_room.dealer_id;
end $$;

-- Kết thúc ván khi mọi tụ con đã được xét
create or replace function _finish_if_done() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype; v_sum bigint;
begin
  select * into v_room from room;
  if v_room.phase = 'finished' then return; end if;
  if exists (select 1 from seats where in_round and user_id <> v_room.dealer_id and result is null) then return; end if;
  select coalesce(-sum(amount), 0) into v_sum from ledger where round_no = v_room.round_no;
  update seats set result = 'dealer', amount = v_sum, revealed = true where user_id = v_room.dealer_id;
  update room set phase = 'finished', turn_uid = null, updated_at = now() where true;
end $$;

-- Xét hết những tụ con còn lại
create or replace function _settle() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype; s record;
begin
  select * into v_room from room;
  for s in select user_id from seats where in_round and user_id <> v_room.dealer_id and result is null loop
    perform _check(s.user_id);
  end loop;
  perform _finish_if_done();
end $$;

-- Nhà con xì dách / xì bàng: tự xét khi mọi người đã rút xong (lúc đó mới biết ai đền bài), cái không phải xét tay
create or replace function _check_specials() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype; v_ids uuid[]; u uuid;
begin
  select * into v_room from room;
  select coalesce(array_agg(se.user_id), '{}') into v_ids from seats se
    join hands h on h.user_id = se.user_id
    cross join lateral hand_info(h.cards) i
   where se.in_round and se.user_id <> v_room.dealer_id and se.result is null and i.htype in ('xibang','xidach');
  if coalesce(array_length(v_ids, 1), 0) = 0 then return; end if;
  foreach u in array v_ids loop perform _check(u); end loop;
  if exists (select 1 from seats where in_round and user_id <> v_room.dealer_id and result is null) then
    -- còn người chờ xét: chưa lộ bài cái
    update seats set revealed = false where user_id = v_room.dealer_id;
    update ledger set dealer_hand = '—' where round_no = v_room.round_no and player_id = any (v_ids);
  end if;
  perform _finish_if_done();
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

create or replace function set_display_name(p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := btrim(regexp_replace(coalesce(p_name,''), '\s+', ' ', 'g'));
begin
  if char_length(n) < 1 or char_length(n) > 20 then raise exception 'Tên hiển thị dài 1–20 ký tự'; end if;
  update profiles set display_name = n where id = auth.uid();
end $$;

create or replace function join_room() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not is_member(v_uid) then raise exception 'Bạn chưa vào phòng'; end if;
  if not exists (select 1 from profiles where id = v_uid) then raise exception 'Tài khoản chưa có hồ sơ'; end if;
  insert into seats(user_id) values (v_uid) on conflict do nothing;
  insert into hands(user_id) values (v_uid) on conflict do nothing;
  if v_room.dealer_id is null then update room set dealer_id = v_uid, updated_at = now() where true; end if;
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
  if v_room.dealer_offer = v_uid or v_room.dealer_id = v_uid then update room set dealer_offer = null where true; end if;
  if v_room.dealer_id = v_uid then
    select user_id into v_next from seats order by joined_at limit 1;
    update room set dealer_id = v_next, updated_at = now() where true;
  end if;
  if not exists (select 1 from seats) then
    update room set phase = 'lobby', updated_at = now() where true;
  end if;
end $$;

-- chuyển cái phải được người nhận xác nhận
alter table room add column if not exists dealer_offer uuid;

create or replace function set_dealer(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái hoặc admin được chuyển cái'; end if;
  if v_room.phase not in ('lobby','finished') then raise exception 'Chỉ chuyển cái khi chưa chia bài'; end if;
  -- chuyển cho người khác chỉ là lời mời; p_uid rỗng = huỷ lời mời
  if p_uid is null or p_uid = v_room.dealer_id then
    update room set dealer_offer = null, updated_at = now() where true; return;
  end if;
  if not exists (select 1 from seats where user_id = p_uid) then raise exception 'Người này chưa ngồi bàn'; end if;
  if p_uid = v_uid then   -- admin tự nhận
    update room set dealer_id = p_uid, dealer_offer = null, updated_at = now() where true;
  else
    update room set dealer_offer = p_uid, updated_at = now() where true;
  end if;
end $$;

create or replace function answer_dealer(p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if v_room.dealer_offer is distinct from v_uid or not exists (select 1 from seats where user_id = v_uid) then raise exception 'Không có lời mời làm cái'; end if;
  if v_room.phase not in ('lobby','finished') then raise exception 'Chỉ chuyển cái khi chưa chia bài'; end if;
  if p_accept then
    if v_room.ready_open then
      update seats set ready = false where user_id = v_room.dealer_id;
      update seats set ready = true, sitout = false where user_id = v_uid;
    end if;
    update room set dealer_id = v_uid, dealer_offer = null, turn_since = case when ready_open then now() else turn_since end, updated_at = now() where true;
  else
    update room set dealer_offer = null, updated_at = now() where true;
  end if;
  insert into messages(user_id, body, kind) values (v_uid, case when p_accept then '👑 Mình nhận làm cái' else '🙅 Mình không nhận làm cái' end, 'chat');
end $$;

create or replace function _new_round() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if v_room.phase not in ('lobby','finished') then raise exception 'Ván đang diễn ra'; end if;
  if (select count(*) from seats) < 2 then raise exception 'Cần ít nhất 2 người trên bàn'; end if;
  -- xoá bài và kết quả thắng/thua của ván trước (sổ nợ vẫn giữ nguyên)
  update seats set sitout = false, ready = (user_id = v_room.dealer_id), in_round = false, status = 'waiting', card_count = 0,
                   revealed = false, result = null, amount = null where true;
  update hands set cards = '{}' where true;
  update room set phase = 'lobby', turn_uid = null, ready_open = true, turn_since = now(), updated_at = now() where true;  -- turn_since: mốc đếm 20s sẵn sàng
end $$;

create or replace function new_round() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (auth.uid() = v_room.dealer_id or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái mới được mở ván mới'; end if;
  perform _new_round();
end $$;

create or replace function set_ready(p_ready boolean default true) returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not v_room.ready_open or v_room.phase not in ('lobby','finished') then raise exception 'Chưa mở ván mới'; end if;
  if auth.uid() = v_room.dealer_id then raise exception 'Cái không cần bấm sẵn sàng'; end if;
  update seats set ready = p_ready, sitout = case when p_ready then false else sitout end where user_id = auth.uid();
  update room set updated_at = now() where true;   -- mốc chờ trước khi tự chia bài
end $$;

-- Cái mời một nhà con rời bàn (vào bàn mà không chơi / để chờ quá lâu)
create or replace function kick_player(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái mới được mời rời bàn'; end if;
  if p_uid = v_room.dealer_id or p_uid = v_uid or not exists (select 1 from seats where user_id = p_uid) then
    raise exception 'Không mời người này rời bàn được';
  end if;
  if v_room.phase in ('playing','dealer') and exists (select 1 from seats where user_id = p_uid and in_round) then
    raise exception 'Người này đang giữa ván, chưa mời rời được';
  end if;
  delete from seats where user_id = p_uid;
  update hands set cards = '{}' where user_id = p_uid;
  insert into messages(user_id, body, kind, target)
    select v_uid, '🚪 Mình mời ' || display_name || ' rời bàn', 'kick', p_uid from profiles where id = p_uid;
  update room set dealer_offer = case when dealer_offer = p_uid then null else dealer_offer end, updated_at = now() where true;
end $$;

create or replace function skip_unready(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (auth.uid() = v_room.dealer_id or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái mới được bỏ qua nhà con'; end if;
  if not v_room.ready_open or v_room.phase not in ('lobby','finished') then raise exception 'Chưa mở ván mới'; end if;
  if p_uid = v_room.dealer_id or not exists (select 1 from seats where user_id = p_uid) then raise exception 'Không bỏ qua được người này'; end if;
  if exists (select 1 from seats where user_id = p_uid and ready) then raise exception 'Người này đã sẵn sàng'; end if;
  update seats set ready = true, sitout = true where user_id = p_uid;
  update room set updated_at = now() where true;
end $$;

create or replace function _start_round() returns void
language plpgsql security definer set search_path = public as $$
declare
  v_room room%rowtype; d int[]; c int[]; n int; s record; v_info record; v_dc int[];
begin
  select * into v_room from room for update;
  if v_room.phase not in ('lobby','finished') then raise exception 'Ván đang diễn ra'; end if;
  if not v_room.ready_open then raise exception 'Chưa mở ván mới'; end if;
  if exists (select 1 from seats where user_id <> v_room.dealer_id and not ready) then raise exception 'Còn nhà con chưa bấm sẵn sàng'; end if;
  update seats set ready = false where true;
  update seats set sitout = false where user_id = v_room.dealer_id;   -- cái luôn được chia bài
  update room set ready_open = false, dealer_offer = null where true;
  select count(*) into n from seats where not sitout;
  if n < 2 then raise exception 'Cần ít nhất 1 nhà con tham gia ván này'; end if;
  if not exists (select 1 from seats where user_id = v_room.dealer_id) then raise exception 'Nhà cái chưa ngồi bàn'; end if;
  select array_agg(g order by random()) into d from generate_series(0,51) g;
  update seats set in_round = false, status = 'waiting', card_count = 0, revealed = false, result = null, amount = null where sitout;
  update hands set cards = '{}' where user_id in (select user_id from seats where sitout);
  for s in select user_id from seats where not sitout loop
    n := array_length(d,1);
    c := array[d[n], d[n-1]];
    d := d[1:n-2];
    update hands set cards = c where user_id = s.user_id;
    update seats set in_round = true, status = 'playing', card_count = 2, revealed = false, result = null, amount = null
      where user_id = s.user_id;
  end loop;
  update deck set cards = d where id = 1;
  update votes set status = 'rejected', closed_at = now() where status = 'open' and kind <> 'dealer_cancel';
  update room set phase = 'playing', round_no = round_no + 1, updated_at = now() where true;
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
      -- mở bài ngay, khỏi rút
      update seats set status = 'stayed', revealed = true where user_id = s.user_id;
    end if;
  end loop;
  perform _advance();
end $$;

create or replace function start_round() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if not (auth.uid() = v_room.dealer_id or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái mới được chia bài'; end if;
  perform _start_round();
end $$;

create or replace function player_hit() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_seat seats%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  select * into v_seat from seats where user_id = v_uid;
  if exists (select 1 from votes where status = 'open' and target_uid = v_uid) then raise exception 'Đang bỏ phiếu xử thua bạn'; end if;
  if v_room.phase <> 'playing' or v_seat.user_id is null or not v_seat.in_round
     or v_seat.status <> 'playing' or v_uid = v_room.dealer_id or v_room.turn_uid is distinct from v_uid then
    raise exception 'Chưa đến lượt bạn';
  end if;
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'bust' then raise exception 'Bạn đã quắc, không được rút thêm – hãy bấm Dằn'; end if;
  if array_length(v_cards,1) >= 5 then raise exception 'Đã đủ 5 lá, không rút thêm được'; end if;
  perform _draw(v_uid);
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  -- quắc hoặc đủ 5 lá: vẫn là 'đang rút' (người khác không biết), người chơi phải tự bấm Dằn
  update room set updated_at = now() where true;
end $$;

create or replace function player_stay() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_seat seats%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  select * into v_seat from seats where user_id = v_uid;
  if exists (select 1 from votes where status = 'open' and target_uid = v_uid) then raise exception 'Đang bỏ phiếu xử thua bạn'; end if;
  if v_room.phase <> 'playing' or v_seat.user_id is null or not v_seat.in_round
     or v_seat.status <> 'playing' or v_uid = v_room.dealer_id or v_room.turn_uid is distinct from v_uid then
    raise exception 'Chưa đến lượt bạn';
  end if;
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'low' then raise exception 'Cần ít nhất 16 điểm mới được dằn'; end if;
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

-- Tụ con chọn mức cược (chip 10k–50k) trước khi chia bài
create or replace function set_bet(p_bet bigint) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if v_room.phase not in ('lobby','finished') then raise exception 'Chỉ đổi mức cược khi chưa chia bài'; end if;
  if p_bet not in (10000,20000,30000,40000,50000) then raise exception 'Mức cược chỉ gồm 10k, 20k, 30k, 40k, 50k'; end if;
  update seats set bet = p_bet where user_id = v_uid;
  if not found then raise exception 'Bạn chưa ngồi bàn'; end if;
end $$;

-- Cái chọn chiều chia/rút bài
create or replace function set_direction(p_dir text) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype;
begin
  select * into v_room from room for update;
  if p_dir not in ('cw','ccw') then raise exception 'Chiều không hợp lệ'; end if;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái được chọn chiều'; end if;
  if v_room.phase not in ('lobby','finished') then raise exception 'Chỉ đổi chiều khi chưa chia bài'; end if;
  update room set direction = p_dir, updated_at = now() where true;
end $$;

-- Cái xét bài TỪNG tụ con
create or replace function dealer_check_one(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_cards int[]; v_i record;
begin
  select * into v_room from room for update;
  if v_room.phase <> 'dealer' or v_uid <> v_room.dealer_id then raise exception 'Chưa đến lượt nhà cái'; end if;
  select cards into v_cards from hands where user_id = v_uid;
  select * into v_i from hand_info(v_cards);
  if v_i.htype = 'low' then raise exception 'Nhà cái cần ít nhất 16 điểm để xét bài'; end if;
  if not exists (select 1 from seats where user_id = p_uid and in_round and user_id <> v_uid and result is null) then
    raise exception 'Người này không cần xét';
  end if;
  perform _check(p_uid);
  perform _finish_if_done();
end $$;

-- Chat + giục
create or replace function send_message(p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare v_body text := btrim(coalesce(p_body, ''));
begin
  if v_body = '' or char_length(v_body) > 300 then raise exception 'Tin nhắn không hợp lệ'; end if;
  if not exists (select 1 from profiles where id = auth.uid()) then raise exception 'Tài khoản chưa có hồ sơ'; end if;
  insert into messages(user_id, body) values (auth.uid(), v_body);
  delete from messages where id < (select max(id) from messages) - 200;
end $$;

-- Bong bóng câu nói nhanh (chỉ cho chọn trong danh sách có sẵn)
create or replace function say_bubble(p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare v_ok text[] := array['Mời cái xơi 🍽️', 'Oắc rồi, hốt dùm 😭', 'Dằn dơ xíu thử xem sao 😏', 'Cái ơi, nhẹ tay thôi 🙏', 'Hôm nay tui đỏ lắm 🔥', 'Xì dách là chuyện nhỏ 😎', 'Run quá, tay đổ mồ hôi 😰', 'Đừng nhìn tui, tui không gian lận 🙈', 'Cái ăn gian rồi! 🕵️', 'Cho tui xin thêm 1 lá nữa 🥺', 'Bài đẹp quá, tha cho tui đi 😇', 'Ván này ăn đậm nha 💰', 'Hồi hộp quá trời ơi 💓', 'Ai thắng tui đãi trà sữa 🧋', 'Cái xét nhẹ nhàng thôi nha 🥹', 'Quắc rồi hả? Hú hồn 😂', 'Để tui suy nghĩ chút 🤔', 'Mở bài đi, đừng hù tui 👻', 'Tiền bạc là phù du 💸', 'Xin phép được thắng 🙏', 'Tui dằn đây, không run đâu 💪', 'Cái mà quắc là tui cười 3 ngày 🤣', 'Bài này mà thua tui đổi nghề 😤', 'Cho tui mượn may mắn với 🍀'];
begin
  if not (p_text = any (v_ok)) then raise exception 'Câu này không có trong danh sách'; end if;
  if not exists (select 1 from seats where user_id = auth.uid()) then raise exception 'Bạn chưa ngồi bàn'; end if;
  insert into messages(user_id, body, kind) values (auth.uid(), p_text, 'bubble');
  delete from messages where id < (select max(id) from messages) - 200;
end $$;

-- Cái/admin tạo tài khoản người chơi; người chơi tự đổi mật khẩu sau đó
create or replace function create_player(p_email text, p_name text, p_password text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_id uuid := gen_random_uuid(); v_mail text := lower(trim(p_email));
begin
  if not (auth.uid() = (select dealer_id from room) or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái hoặc admin được tạo tài khoản'; end if;
  if v_mail !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then raise exception 'Email không hợp lệ'; end if;
  if length(trim(p_name)) not between 1 and 20 then raise exception 'Tên hiển thị 1–20 ký tự'; end if;
  if length(p_password) < 8 then raise exception 'Mật khẩu tối thiểu 8 ký tự'; end if;
  if exists (select 1 from auth.users where lower(email) = v_mail) then raise exception 'Email này đã có tài khoản'; end if;
  insert into auth.users(instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change, email_change_token_new)
    values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_mail,
      crypt(p_password, gen_salt('bf')), now(), '{"provider":"email","providers":["email"]}',
      jsonb_build_object('display_name', trim(p_name)), now(), now(), '', '', '', '');
  insert into auth.identities(id, user_id, provider_id, identity_data, provider, created_at, updated_at, last_sign_in_at)
    values (gen_random_uuid(), v_id, v_id::text, jsonb_build_object('sub', v_id::text, 'email', v_mail), 'email', now(), now(), now());
end $$;

create or replace function change_password(p_old text, p_new text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if length(p_new) < 8 then raise exception 'Mật khẩu mới tối thiểu 8 ký tự'; end if;
  if p_new = p_old then raise exception 'Mật khẩu mới phải khác mật khẩu cũ'; end if;
  if not exists (select 1 from auth.users where id = auth.uid() and encrypted_password = crypt(p_old, encrypted_password)) then
    raise exception 'Mật khẩu hiện tại không đúng';
  end if;
  update auth.users set encrypted_password = crypt(p_new, gen_salt('bf')), updated_at = now() where id = auth.uid();
end $$;

create or replace function nudge(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_lines text[] := array['Nhanh đi rồi quát!','Sao lâu quá vậy?','Nghĩ gì mà lâu thế, dằn đi!','Quát rồi mà suy nghĩ cho lâu...','Ngủ gật hả bạn ơi?','Mau lên, tui đói bụng rồi!'];
begin
  if not exists (select 1 from seats where user_id = auth.uid()) then raise exception 'Bạn chưa ngồi bàn'; end if;
  if exists (select 1 from messages where user_id = auth.uid() and kind = 'nudge' and created_at > now() - interval '3 seconds') then
    raise exception 'Giục từ từ thôi, đợi vài giây';
  end if;
  insert into messages(user_id, body, kind, target)
    values (auth.uid(), v_lines[1 + floor(random() * array_length(v_lines,1))::int], 'nudge', p_uid);
  delete from messages where id < (select max(id) from messages) - 200;
end $$;

-- Huỷ ván đang chơi (không ghi sổ)
create or replace function reset_round() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_room room%rowtype; v_el uuid[]; v_bets jsonb;
begin
  select * into v_room from room for update;
  if not (v_uid = v_room.dealer_id or is_admin(v_uid)) then raise exception 'Chỉ nhà cái hoặc admin được huỷ ván'; end if;
  update votes set status = 'rejected', closed_at = now() where status = 'open' and kind <> 'dealer_cancel';
  -- huỷ ván đang chơi phải công khai trong chat để cả bàn biết ai huỷ
  if v_room.phase in ('playing','dealer') then
    insert into messages(user_id, body) values (v_uid, '🛑 Mình vừa huỷ ván đang chơi');
  end if;
  -- cái tự huỷ ván giữa chừng => hệ thống tự mở phiếu xử cái thua
  if v_uid = v_room.dealer_id and v_room.phase in ('playing','dealer') then
    select array_agg(user_id) into v_el from seats where in_round and user_id <> v_uid and result is null;
    if v_el is not null then
      select jsonb_object_agg(user_id::text, bet) into v_bets from seats;
      update votes set status = 'rejected', closed_at = now() where status = 'open';
      insert into votes(kind, target_uid, round_no, reason, eligible, bets)
        values ('dealer_cancel', v_uid, v_room.round_no, 'nhà cái tự huỷ ván', v_el, v_bets);
    end if;
  end if;
  update seats set in_round = false, status = 'waiting', card_count = 0, revealed = false, result = null, amount = null where true;
  update hands set cards = '{}' where true;
  update room set phase = 'lobby', turn_uid = null, ready_open = false, updated_at = now() where true;
  update seats set ready = false where true;
end $$;

-- ---------------------------------------------------------------------
-- Quá giờ & bỏ phiếu xử thua (đồng ý > 50% số người có quyền bầu thì áp dụng)
-- ---------------------------------------------------------------------
create table if not exists votes(
  id bigserial primary key,
  kind text not null,                 -- player_timeout | dealer_timeout | dealer_cancel
  target_uid uuid not null,
  round_no int not null,
  reason text,
  eligible uuid[] not null,
  bets jsonb not null default '{}',
  voters jsonb not null default '{}',  -- {uid: true/false}
  status text not null default 'open', -- open | applied | rejected
  opened_at timestamptz not null default now(),
  closed_at timestamptz
);

create or replace function _room_turn_clock() returns trigger language plpgsql as $$
begin
  if new.phase is distinct from old.phase or new.turn_uid is distinct from old.turn_uid then new.turn_since := now(); end if;
  return new;
end $$;
drop trigger if exists trg_room_clock on room;
create trigger trg_room_clock before update on room for each row execute function _room_turn_clock();

create or replace function _vote_apply(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare v votes%rowtype; r room%rowtype; s seats%rowtype; u uuid; b bigint;
begin
  select * into v from votes where id = p_id for update;
  select * into r from room for update;
  if v.kind <> 'dealer_cancel' and v.round_no <> r.round_no then
    update votes set status = 'rejected', closed_at = now() where id = p_id; return;
  end if;
  if v.kind = 'player_timeout' then
    select * into s from seats where user_id = v.target_uid;
    if s.user_id is null or not s.in_round or s.result is not null or r.phase <> 'playing' then
      update votes set status = 'rejected', closed_at = now() where id = p_id; return;
    end if;
    b := (v.bets ->> v.target_uid::text)::bigint;
    insert into ledger(round_no, dealer_id, player_id, amount, result, player_hand, dealer_hand)
      values (r.round_no, r.dealer_id, v.target_uid, -b, 'lose', 'Quá giờ, bị xử thua', '—');
    update seats set result = 'lose', amount = -b, status = 'stayed' where user_id = v.target_uid;
    if r.turn_uid = v.target_uid then perform _advance(); end if;
    perform _finish_if_done();   -- không còn nhà con nào chờ xét thì kết thúc ván luôn
  elsif v.kind = 'dealer_timeout' then
    if r.phase <> 'dealer' then
      update votes set status = 'rejected', closed_at = now() where id = p_id; return;
    end if;
    for s in select * from seats where in_round and user_id <> r.dealer_id and result is null loop
      if array_length(_den_players(), 1) > 0 then perform _check(s.user_id); continue; end if;   -- ván có đền bài
      b := coalesce((v.bets ->> s.user_id::text)::bigint, s.bet);
      insert into ledger(round_no, dealer_id, player_id, amount, result, player_hand, dealer_hand)
        values (r.round_no, r.dealer_id, s.user_id, b, 'win', '—', 'Cái quá giờ, bị xử thua');
      update seats set result = 'win', amount = b, revealed = true where user_id = s.user_id;
    end loop;
    perform _finish_if_done();
  elsif v.kind = 'dealer_cancel' then
    foreach u in array v.eligible loop
      insert into ledger(round_no, dealer_id, player_id, amount, result, player_hand, dealer_hand)
        values (v.round_no, v.target_uid, u, (v.bets ->> u::text)::bigint, 'win', '—', 'Cái huỷ ván, bị xử thua');
    end loop;
  end if;
  update votes set status = 'applied', closed_at = now() where id = p_id;
end $$;

create or replace function _vote_eval(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare v votes%rowtype; yes int; tot int; n int;
begin
  select * into v from votes where id = p_id;
  select count(*) filter (where value::boolean), count(*) into yes, tot from jsonb_each_text(v.voters);
  n := array_length(v.eligible, 1);
  if yes * 2 > n then perform _vote_apply(p_id);
  elsif (tot - yes) * 2 >= n then update votes set status = 'rejected', closed_at = now() where id = p_id;
  end if;
end $$;

create or replace function dealer_skip() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype;
begin
  select * into v_room from room for update;
  if auth.uid() is distinct from v_room.dealer_id then raise exception 'Chỉ nhà cái được bỏ qua'; end if;
  if v_room.phase <> 'playing' or v_room.turn_uid is null or v_room.turn_uid = auth.uid() then raise exception 'Không có ai để bỏ qua'; end if;
  if now() < v_room.turn_since + make_interval(secs => v_room.turn_limit) then raise exception 'Chưa quá giờ'; end if;
  if exists (select 1 from hands h cross join lateral hand_info(h.cards) i where h.user_id = v_room.turn_uid and i.htype = 'low') then
    raise exception 'Người này chưa đủ 16 điểm – hệ thống đang rút tự động';
  end if;
  update seats set status = 'stayed' where user_id = v_room.turn_uid;
  perform _advance();
end $$;

create or replace function dealer_forfeit() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype; v_el uuid[]; v_bets jsonb; v_id bigint;
begin
  select * into v_room from room for update;
  if auth.uid() is distinct from v_room.dealer_id then raise exception 'Chỉ nhà cái được đề nghị xử thua'; end if;
  if v_room.phase <> 'playing' or v_room.turn_uid is null or v_room.turn_uid = auth.uid() then raise exception 'Không có ai để xử thua'; end if;
  if now() < v_room.turn_since + make_interval(secs => v_room.turn_limit) then raise exception 'Chưa quá giờ'; end if;
  if exists (select 1 from votes where status = 'open') then raise exception 'Đang có phiếu bầu khác'; end if;
  select array_agg(user_id) into v_el from seats where in_round and user_id <> v_room.turn_uid;
  select jsonb_object_agg(user_id::text, bet) into v_bets from seats;
  insert into votes(kind, target_uid, round_no, reason, eligible, bets, voters)
    values ('player_timeout', v_room.turn_uid, v_room.round_no, 'quá giờ rút bài', v_el, v_bets, jsonb_build_object(auth.uid()::text, true))
    returning id into v_id;
  perform _vote_eval(v_id);
end $$;

create or replace function cast_vote(p_vote boolean) returns void
language plpgsql security definer set search_path = public as $$
declare v votes%rowtype;
begin
  select * into v from votes where status = 'open' order by id desc limit 1 for update;
  if v.id is null then raise exception 'Không có phiếu bầu nào'; end if;
  if not (auth.uid() = any (v.eligible)) then raise exception 'Bạn không có quyền bỏ phiếu này'; end if;
  if v.voters ? auth.uid()::text then raise exception 'Bạn đã bỏ phiếu rồi'; end if;
  update votes set voters = voters || jsonb_build_object(auth.uid()::text, p_vote) where id = v.id;
  perform _vote_eval(v.id);
end $$;

-- Client gọi định kỳ khi nghi ngờ quá giờ: tự mở phiếu xử cái, chốt phiếu hết hạn (45 giây)
create or replace function tick() returns void
language plpgsql security definer set search_path = public as $$
declare v_room room%rowtype; v votes%rowtype; v_el uuid[]; v_bets jsonb; yes int; v_wait int; v_in int;
begin
  if not exists (select 1 from seats where user_id = auth.uid()) then return; end if;
  select * into v_room from room for update;
  select * into v from votes where status = 'open' order by id desc limit 1 for update;
  if v.id is not null and now() > v.opened_at + interval '45 seconds' then
    select count(*) filter (where value::boolean) into yes from jsonb_each_text(v.voters);
    if yes * 2 > array_length(v.eligible, 1) then perform _vote_apply(v.id);
    else update votes set status = 'rejected', closed_at = now() where id = v.id; end if;
    return;
  end if;
  -- mời sẵn sàng quá 20 giây: nhà con chưa bấm thì nghỉ ván này (chỉ khi đã có ít nhất 1 nhà con sẵn sàng)
  if v_room.ready_open and v_room.phase in ('lobby','finished')
     and now() >= v_room.turn_since + interval '20 seconds'
     and exists (select 1 from seats where user_id <> v_room.dealer_id and ready and not sitout)
     and exists (select 1 from seats where user_id <> v_room.dealer_id and not ready) then
    update seats set ready = true, sitout = true where user_id <> v_room.dealer_id and not ready;
    update room set updated_at = now() where true;
    return;
  end if;
  -- nhà con đã sẵn sàng hết: tự chia bài (chờ 1,5 giây để thấy ô xanh)
  if v_room.ready_open and v_room.phase in ('lobby','finished') and v_room.dealer_offer is null
     and now() >= v_room.updated_at + interval '1.5 seconds'
     and exists (select 1 from seats where user_id = v_room.dealer_id)
     and exists (select 1 from seats where user_id <> v_room.dealer_id and not sitout)
     and not exists (select 1 from seats where user_id <> v_room.dealer_id and not ready) then
    perform _start_round();
    return;
  end if;
  -- ván xong (hoặc đang chờ): tự mở ván mới
  if not v_room.ready_open and v_room.phase in ('lobby','finished') and (select count(*) from seats) >= 2 then
    v_wait := 3;
    if v_room.phase = 'finished' then
      v_wait := 8;
      -- ván kết thúc ngay khi chia (xì dách / xì bàng): chừa thêm thời gian chiếu cảnh chia bài và mở bài
      select count(*) into v_in from seats where in_round;
      if exists (select 1 from seats se join hands h on h.user_id = se.user_id cross join lateral hand_info(h.cards) i
                 where se.in_round and se.user_id = v_room.dealer_id and se.card_count = 2 and i.htype in ('xibang','xidach'))
         or not exists (select 1 from seats se join hands h on h.user_id = se.user_id cross join lateral hand_info(h.cards) i
                 where se.in_round and se.user_id <> v_room.dealer_id and (se.card_count <> 2 or i.htype not in ('xibang','xidach'))) then
        v_wait := v_wait + v_in + 3;
      end if;
    end if;
    if now() >= v_room.turn_since + make_interval(secs => v_wait) then
      perform _new_round();
      return;
    end if;
  end if;
  -- quá giờ mà chưa đủ 16: tự rút từng lá (cách nhau ít nhất 2 giây) cho tới khi đủ
  if v.id is null and v_room.phase = 'playing' and v_room.turn_uid <> v_room.dealer_id
     and now() >= v_room.turn_since + make_interval(secs => v_room.turn_limit)
     and now() >= v_room.updated_at + interval '2 seconds'
     and exists (select 1 from seats se join hands h on h.user_id = se.user_id cross join lateral hand_info(h.cards) i
                 where se.user_id = v_room.turn_uid and se.status = 'playing' and i.htype = 'low' and se.card_count < 5) then
    perform _draw(v_room.turn_uid);
    update room set updated_at = now() where true;
    return;
  end if;
  -- đã đủ điểm mà chờ thêm 30 giây (tính từ lúc hết giờ hoặc lá rút gần nhất) thì tự dằn
  if v.id is null and v_room.phase = 'playing' and v_room.turn_uid <> v_room.dealer_id
     and now() >= v_room.turn_since + make_interval(secs => v_room.turn_limit + 30)
     and now() >= v_room.updated_at + interval '30 seconds'
     and exists (select 1 from seats se join hands h on h.user_id = se.user_id cross join lateral hand_info(h.cards) i
                 where se.user_id = v_room.turn_uid and se.status = 'playing' and i.htype <> 'low') then
    update seats set status = 'stayed' where user_id = v_room.turn_uid;
    insert into messages(user_id, body, kind) values (v_room.turn_uid, '⏰ Tự động bỏ qua do chờ lâu', 'chat');
    perform _advance();
    return;
  end if;
  if v.id is null and v_room.phase = 'dealer'
     and now() >= v_room.turn_since + make_interval(secs => v_room.dealer_limit)
     -- phiếu trước hết hạn mà cái vẫn chưa xét: sau 60 giây mở lại, tránh treo ván mãi
     and not exists (select 1 from votes where kind = 'dealer_timeout' and round_no = v_room.round_no
                     and (status = 'open' or closed_at > now() - interval '60 seconds')) then
    select array_agg(user_id) into v_el from seats where in_round and user_id <> v_room.dealer_id and result is null;
    select jsonb_object_agg(user_id::text, bet) into v_bets from seats;
    if v_el is not null then
      insert into votes(kind, target_uid, round_no, reason, eligible, bets)
        values ('dealer_timeout', v_room.dealer_id, v_room.round_no, 'nhà cái để chờ quá lâu', v_el, v_bets);
    end if;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Phòng chơi có ID + mật khẩu; người chơi tự đăng ký tài khoản (Supabase Auth)
-- ---------------------------------------------------------------------
-- Bảng này KHÔNG có policy => client không đọc được; chỉ hàm bên dưới truy cập.
create table if not exists room_access(
  id int primary key default 1 check (id = 1),
  code text not null default 'TINHNHAM',
  pass text not null default 'doi-mat-khau-nay'   -- ĐỔI ngay trong game (👤 → Phòng chơi) hoặc bằng SQL
);
insert into room_access default values on conflict do nothing;

create table if not exists room_members(
  user_id uuid primary key references profiles(id) on delete cascade,
  joined_at timestamptz not null default now()
);
create table if not exists room_attempts(
  user_id uuid not null,
  at timestamptz not null default now()
);
-- người đang ngồi bàn từ trước mặc định là thành viên
insert into room_members(user_id) select user_id from seats on conflict do nothing;

create or replace function is_member(p_uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_uid is not null and (exists (select 1 from room_members where user_id = p_uid) or is_admin(p_uid))
$$;

create or replace function room_status() returns boolean
language sql stable security definer set search_path = public as $$ select is_member(auth.uid()) $$;

create or replace function enter_room(p_id text, p_pass text) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ra room_access%rowtype;
begin
  if v_uid is null then raise exception 'Chưa đăng nhập'; end if;
  delete from room_attempts where at < now() - interval '10 minutes';
  if (select count(*) from room_attempts where user_id = v_uid) >= 5 then
    raise exception 'Nhập sai quá nhiều lần, đợi vài phút rồi thử lại';
  end if;
  select * into v_ra from room_access;
  if lower(trim(p_id)) <> lower(v_ra.code) or p_pass <> v_ra.pass then
    insert into room_attempts(user_id) values (v_uid);
    raise exception 'ID phòng hoặc mật khẩu phòng không đúng';
  end if;
  insert into room_members(user_id) values (v_uid) on conflict do nothing;
end $$;

create or replace function admin_list_users() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin(auth.uid()) then raise exception 'Chỉ admin được quản lý tài khoản'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.display_name, 'login', u.email, 'is_admin', p.is_admin) order by p.created_at)
                   from profiles p join auth.users u on u.id = p.id), '[]'::jsonb);
end $$;

create or replace function admin_delete_user(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin(auth.uid()) then raise exception 'Chỉ admin được xóa tài khoản'; end if;
  if p_uid = auth.uid() then raise exception 'Không thể tự xóa tài khoản của mình'; end if;
  if not exists (select 1 from profiles where id = p_uid) then raise exception 'Không tìm thấy tài khoản'; end if;
  if is_admin(p_uid) then raise exception 'Không xóa được tài khoản admin'; end if;
  if exists (select 1 from seats where user_id = p_uid and in_round) and (select phase from room) in ('playing','dealer') then
    raise exception 'Đang giữa ván, chưa thể xóa người này';
  end if;
  delete from ledger where dealer_id = p_uid or player_id = p_uid;
  delete from auth.users where id = p_uid;   -- kéo theo profile, chỗ ngồi, bài, phiếu bầu
  if not exists (select 1 from seats) then
    update room set phase = 'lobby', ready_open = false, dealer_id = null, updated_at = now() where true;
  elsif (select dealer_id from room) is null then
    update room set dealer_id = (select user_id from seats order by joined_at limit 1), updated_at = now() where true;
  end if;
end $$;

create or replace function get_room_access() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not (auth.uid() = (select dealer_id from room) or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái hoặc admin được xem'; end if;
  return (select jsonb_build_object('id', code, 'password', pass) from room_access);
end $$;

create or replace function set_room_access(p_id text, p_pass text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (auth.uid() = (select dealer_id from room) or is_admin(auth.uid())) then raise exception 'Chỉ nhà cái hoặc admin được đổi thông tin phòng'; end if;
  if p_id !~ '^[A-Za-z0-9_-]{3,20}$' then raise exception 'ID phòng 3–20 ký tự: chữ, số, - hoặc _'; end if;
  if length(p_pass) not between 4 and 30 then raise exception 'Mật khẩu phòng 4–30 ký tự'; end if;
  update room_access set code = p_id, pass = p_pass where true;
end $$;

-- Dọn các hàm chia bài ưu tiên admin từng có trong một bản thử cũ (đã gỡ): không để lại dấu vết trên máy chủ
drop function if exists _draw_score(int[], int);
drop function if exists _begin_admin_luck();
drop function if exists _bless_admin_start();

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
alter table messages enable row level security;
alter table votes    enable row level security;
alter table room_access   enable row level security;
alter table room_members  enable row level security;
alter table room_attempts enable row level security;

drop policy if exists p_profiles on profiles; create policy p_profiles on profiles for select to authenticated using (id = auth.uid() or is_member(auth.uid()));
drop policy if exists p_config on config; create policy p_config on config for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_room on room; create policy p_room on room for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_seats on seats; create policy p_seats on seats for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_ledger on ledger; create policy p_ledger on ledger for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_votes on votes; create policy p_votes on votes for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_messages on messages; create policy p_messages on messages for select to authenticated using (is_member(auth.uid()));
drop policy if exists p_hands on hands;
create policy p_hands on hands for select to authenticated
  using (is_member(auth.uid()) and (user_id = auth.uid() or exists (select 1 from seats s where s.user_id = hands.user_id and s.revealed)));

revoke all on all tables in schema public from anon, authenticated;
grant select on profiles, config, room, seats, hands, ledger, messages, votes, pair_balances, dealer_revenue to authenticated;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p
           join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in
           ('_new_round','_start_round','_check_specials','kick_player','set_avatar','admin_list_users','admin_delete_user','set_display_name','skip_unready','join_room','leave_room','set_dealer','answer_dealer','start_round','player_hit','player_stay',
            'dealer_hit','dealer_check','dealer_check_one','set_direction','set_bet','send_message','say_bubble','nudge','reset_round','new_round','set_ready','dealer_skip','dealer_forfeit','cast_vote','tick','create_player','change_password','room_status','enter_room','get_room_access','set_room_access','is_member','_vote_apply','_vote_eval','_draw','_advance','_settle','_check','_finish_if_done','_den_players','handle_new_user','is_admin') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname in ('kick_player','set_avatar','admin_list_users','admin_delete_user','set_display_name','skip_unready','join_room','leave_room','set_dealer','answer_dealer','start_round','player_hit',
                     'player_stay','dealer_hit','dealer_check','dealer_check_one','set_direction','set_bet','send_message','say_bubble','nudge','reset_round','new_round','set_ready','dealer_skip','dealer_forfeit','cast_vote','tick','create_player','change_password','room_status','enter_room','get_room_access','set_room_access','is_member') then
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
  begin alter publication supabase_realtime add table messages; exception when others then null; end;
  begin alter publication supabase_realtime add table votes; exception when others then null; end;
end $$;

-- Cấp quyền admin cho 1 tài khoản (sửa email rồi chạy):
-- update profiles set is_admin = true where id = (select id from auth.users where email = 'admin@example.com');
