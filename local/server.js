// Máy chủ chạy thử LOCAL thay cho Supabase: node local/server.js
// Không cần cài thư viện. Dữ liệu lưu ở local/data.json, tài khoản ở local/users.json.
const http = require('http'), fs = require('fs'), path = require('path'), crypto = require('crypto');
const ROOT = path.join(__dirname, '..');
const DATA = path.join(__dirname, 'data.json');
const USERS = path.join(__dirname, 'users.json');
const PORT = +process.env.PORT || 3000, HOST = process.env.HOST || '127.0.0.1';

/* ---------- tài khoản ---------- */
const AVATARS = ['🤡','🐷','🐸','🦆','🐵','🦄','🐔','🐙','🦖','👽','🤖','🥸'];
if (!fs.existsSync(USERS)) {
  const names = ['Admin', 'Tèo', 'Tí', 'Bống', 'Cu Cải'], mails = ['admin', 'teo', 'ti', 'bong', 'cucai'];
  fs.writeFileSync(USERS, JSON.stringify(names.map((n, i) => ({
    id: crypto.randomUUID(), email: mails[i] + '@local.test', password: 'xidach' + (i + 1) + '!',
    display_name: n, is_admin: i === 0, avatar: AVATARS[i]
  })), null, 2));
}
const users = JSON.parse(fs.readFileSync(USERS, 'utf8'));
const saveUsers = () => fs.writeFileSync(USERS, JSON.stringify(users, null, 2));
users.forEach(u => { if (!u.username) u.username = String(u.email || u.display_name).split('@')[0].toLowerCase(); });

/* ---------- mật khẩu băm, mã khôi phục, giới hạn thử sai ---------- */
const hashPw = pw => { const salt = crypto.randomBytes(16).toString('hex'); return salt + ':' + crypto.scryptSync(pw, salt, 32).toString('hex'); };
const checkPw = (u, pw) => {
  if (u.pw_hash) { const [salt, h] = u.pw_hash.split(':'); const x = crypto.scryptSync(String(pw), salt, 32); return crypto.timingSafeEqual(x, Buffer.from(h, 'hex')); }
  return u.password === pw;                       // tài khoản cũ: nâng cấp lên băm khi đăng nhập
};
const setPw = (u, pw) => { u.pw_hash = hashPw(pw); delete u.password; };
const normCode = c => String(c || '').toUpperCase().replace(/[^A-Z0-9]/g, '');
const hashCode = c => crypto.createHash('sha256').update(normCode(c)).digest('hex');
const newCode = () => { const A = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; let s = ''; for (let i = 0; i < 12; i++) s += A[crypto.randomInt(A.length)]; return s.match(/.{4}/g).join('-'); };
const fails = {};   // khoá -> [thời điểm thử sai]
const tooMany = (k, max = 5, win = 600000) => { const now = Date.now(); fails[k] = (fails[k] || []).filter(t => now - t < win); return fails[k].length >= max; };
const failed = k => { (fails[k] = fails[k] || []).push(Date.now()); };
const findUser = id => { id = String(id || '').trim().toLowerCase(); return users.find(x => x.username === id || String(x.email || '').toLowerCase() === id); };

/* ---------- trạng thái ---------- */
let db = {
  profiles: {}, room: { id: 1, phase: 'lobby', dealer_id: null, round_no: 0, direction: 'cw', turn_uid: null, updated_at: new Date().toISOString() },
  seats: [], hands: {}, deck: [], ledger: [], ledgerSeq: 0, tokens: {}, messages: [], msgSeq: 0,
  config: { id: 1, stake: 10000, mult_xibang: 1, mult_xidach: 1, mult_ngulinh: 1 }
};
if (fs.existsSync(DATA)) { try { db = Object.assign(db, JSON.parse(fs.readFileSync(DATA, 'utf8'))); } catch (e) {} }
db.room = Object.assign({ direction: 'cw', turn_uid: null, ready_open: false }, db.room);
db.members = db.members || {};
db.seats.forEach(s => { db.members[s.user_id] = true; });          // người đang ngồi bàn mặc định đã vào phòng
if (!db.roomAccess) {
  db.roomAccess = { id: 'TINHNHAM', password: String(crypto.randomInt(100000, 999999)) };
  fs.writeFileSync(path.join(__dirname, 'room-access.txt'), 'ID phòng: ' + db.roomAccess.id + '\nMật khẩu phòng: ' + db.roomAccess.password + '\n');
}
db.seats.forEach(s => { s.ready = !!s.ready; s.bet = s.bet || 10000; if (s.status === 'bust') s.status = 'stayed'; });
db.config = Object.assign({}, db.config, { mult_xibang: 1, mult_xidach: 1, mult_ngulinh: 1 }); // thắng/thua đúng tiền cược
for (const u of users) {
  const old = db.profiles[u.id] || {};
  db.profiles[u.id] = { id: u.id, display_name: u.display_name, avatar: old.avatar || u.avatar, is_admin: u.is_admin, created_at: old.created_at || new Date().toISOString() };
}
const save = () => fs.writeFileSync(DATA, JSON.stringify(db));

/* ---------- tính bài (giống SQL) ---------- */
function hand(c) {
  const n = c.length; let aces = 0, base = 0;
  c.forEach(x => { const r = x % 13; if (r === 0) aces++; else base += Math.min(r + 1, 10); });
  const cf = db.config;
  if (n === 2 && aces === 2) return { t: 'xibang', total: 22, score: 1000, mult: cf.mult_xibang };
  if (n === 2 && aces === 1 && base === 10) return { t: 'xidach', total: 21, score: 900, mult: cf.mult_xidach };
  let sums = [base];
  for (let i = 0; i < aces; i++) sums = sums.flatMap(s => [s + 1, s + 10, s + 11]);
  const ok = sums.filter(s => s <= 21);
  if (!ok.length) return { t: 'bust', total: Math.min(...sums), score: 0, mult: 1 };
  const total = Math.max(...ok);
  if (n >= 5) return { t: 'ngulinh', total, score: 800 + (22 - total), mult: cf.mult_ngulinh };
  if (total < 16) return { t: 'low', total, score: -1, mult: 1 };
  return { t: 'normal', total, score: total, mult: 1 };
}
const label = h => ({ xibang: 'Xì bàng', xidach: 'Xì dách', ngulinh: 'Ngũ linh ' + h.total, bust: 'Quắc ' + h.total, low: '' + h.total, normal: '' + h.total })[h.t];

/* ---------- luật chơi (giống các hàm SQL) ---------- */
const R = () => db.room, seatOf = u => db.seats.find(s => s.user_id === u);
const fail = m => { throw new Error(m); };
const TURN_LIMIT = +process.env.TURN_LIMIT || 60, DEALER_LIMIT = +process.env.DEALER_LIMIT || 90, VOTE_LIFE = +process.env.VOTE_LIFE || 45; // giây
const READY_LIMIT = +process.env.READY_LIMIT || 20; // giây chờ nhà con bấm sẵn sàng
const AUTO_STAY = +process.env.AUTO_STAY || 30; // chờ thêm chừng này giây sau khi quá giờ thì tự dằn
const DEAL_WAIT = 1.5, NEXT_WAIT = 8;           // giây: đủ sẵn sàng rồi chia bài / xem kết quả rồi sang ván mới
const touch = () => {
  db.room.updated_at = new Date().toISOString();
  const k = db.room.phase + '|' + db.room.turn_uid;
  if (db.turnKey !== k) { db.turnKey = k; db.room.turn_since = db.room.updated_at; }
  db.room.turn_limit = TURN_LIMIT; db.room.dealer_limit = DEALER_LIMIT;
};
function draw(u) {
  if (!db.deck.length) fail('Hết bài');
  const x = db.deck.pop(); db.hands[u].push(x); seatOf(u).card_count++; return x;
}
function advance() {
  if (R().phase !== 'playing') return;
  const ring = db.seats, n = ring.length, d = ring.findIndex(s => s.user_id === R().dealer_id), step = R().direction === 'ccw' ? -1 : 1;
  for (let k = 1; k < n; k++) {
    const s = ring[(((d + k * step) % n) + n) % n];
    if (s.in_round && s.status === 'playing') { R().turn_uid = s.user_id; touch(); return; }
  }
  R().phase = 'dealer'; R().turn_uid = R().dealer_id; touch();
  checkSpecials();
}
const isSpecial = u => ['xibang', 'xidach'].includes(hand(db.hands[u]).t);
// Nhà con xì dách / xì bàng: tự xét khi mọi người đã rút xong (lúc đó mới biết ai đền bài), cái không phải xét tay
function checkSpecials() {
  const list = db.seats.filter(s => s.in_round && s.user_id !== R().dealer_id && !s.result && isSpecial(s.user_id));
  if (!list.length) return;
  list.forEach(s => check(s.user_id));
  if (db.seats.some(s => s.in_round && s.user_id !== R().dealer_id && !s.result)) {
    // còn người chờ xét: chưa lộ bài cái
    seatOf(R().dealer_id).revealed = false;
    db.ledger.filter(l => l.round_no === R().round_no && list.some(s => s.user_id === l.player_id)).forEach(l => { l.dealer_hand = '—'; });
  }
  finishIfDone();
}
function check(u) {
  const s = seatOf(u); if (!s || s.result) return;
  const dh = hand(db.hands[R().dealer_id]), ph = hand(db.hands[u]); let res, amt;
  if (ph.score === dh.score) { res = 'push'; amt = 0; }
  else if (ph.score > dh.score) { res = 'win'; amt = (s.bet || 10000) * ph.mult; }
  else { res = 'lose'; amt = -(s.bet || 10000) * dh.mult; }
  // đền bài: nhà con từ 28 điểm thua cược cho cái và trả mỗi nhà con không phạm đúng tiền cược của họ;
  // nhà con không phạm được nhận (số người đền × tiền cược), thay cho kết quả với cái
  const { dens, others } = denInfo(), den = dens.some(x => x.user_id === u);
  if (den) { res = 'lose'; amt = -((s.bet || 10000) * dh.mult + others.reduce((a, x) => a + (x.bet || 10000), 0)); }
  else if (dens.length) { res = 'win'; amt = (s.bet || 10000) * dens.length; }
  db.ledger.push({ id: ++db.ledgerSeq, round_no: R().round_no, dealer_id: R().dealer_id, player_id: u, amount: amt, result: res,
    player_hand: den ? 'Đền bài – ' + label(ph) : dens.length ? label(ph) + ' (được đền)' : label(ph), dealer_hand: label(dh), created_at: new Date().toISOString() });
  s.result = res; s.amount = amt; s.revealed = true; seatOf(R().dealer_id).revealed = true;
}
const isDen = h => h.t === 'bust' && h.total >= 28;
// tụ con trong ván (trừ người đã bị xử thua vì quá giờ), chia ra: phải đền / không phạm
function denInfo() {
  const out = new Set(db.ledger.filter(l => l.round_no === R().round_no && l.player_hand.startsWith('Quá giờ')).map(l => l.player_id));
  const seats = db.seats.filter(s => s.in_round && s.user_id !== R().dealer_id && !out.has(s.user_id));
  const dens = seats.filter(s => isDen(hand(db.hands[s.user_id])));
  return { dens, others: seats.filter(s => !dens.includes(s)) };
}
function finishIfDone() {
  if (R().phase === 'finished' || db.seats.some(s => s.in_round && s.user_id !== R().dealer_id && !s.result)) return;
  const sum = -db.ledger.filter(l => l.round_no === R().round_no).reduce((a, l) => a + l.amount, 0);
  Object.assign(seatOf(R().dealer_id), { result: 'dealer', amount: sum, revealed: true });
  R().phase = 'finished'; R().turn_uid = null; touch();
}
function settle() {
  db.seats.filter(s => s.in_round && s.user_id !== R().dealer_id && !s.result).forEach(s => check(s.user_id));
  finishIfDone();
}
/* ---------- tự động mở ván & chia bài ---------- */
const betweenRounds = () => ['lobby', 'finished'].includes(R().phase);
function openRound() {
  if (!betweenRounds()) fail('Ván đang diễn ra');
  if (db.seats.length < 2) fail('Cần ít nhất 2 người trên bàn');
  db.seats.forEach(s => { Object.assign(s, { sitout: false, ready: s.user_id === R().dealer_id, in_round: false, status: 'waiting', card_count: 0, revealed: false, result: null, amount: null }); });
  for (const k in db.hands) db.hands[k] = [];   // xoá bài và kết quả thắng/thua ván trước
  R().phase = 'lobby'; R().turn_uid = null; R().ready_open = true; touch(); R().turn_since = R().updated_at;
}
function dealRound() {
  if (!betweenRounds()) fail('Ván đang diễn ra');
  if (db.seats.length < 2) fail('Cần ít nhất 2 người trên bàn');
  if (!R().ready_open) fail('Chưa mở ván mới');
  if (db.seats.some(s => s.user_id !== R().dealer_id && !s.ready)) fail('Còn nhà con chưa bấm sẵn sàng');
  if (!seatOf(R().dealer_id)) fail('Nhà cái chưa ngồi bàn');
  db.deck = [...Array(52).keys()];
  for (let i = 51; i > 0; i--) { const j = crypto.randomInt(i + 1); [db.deck[i], db.deck[j]] = [db.deck[j], db.deck[i]]; }
  if (db.seats.filter(s => !s.sitout).length < 2) fail('Cần ít nhất 1 nhà con tham gia ván này');
  for (const s of db.seats) {
    if (s.sitout) { db.hands[s.user_id] = []; Object.assign(s, { in_round: false, status: 'waiting', card_count: 0, revealed: false, result: null, amount: null }); continue; }
    db.hands[s.user_id] = [db.deck.pop(), db.deck.pop()];
    Object.assign(s, { in_round: true, status: 'playing', card_count: 2, revealed: false, result: null, amount: null });
  }
  if (openVote() && openVote().kind !== 'dealer_cancel') closeVote('rejected');
  R().ready_open = false; R().dealer_offer = null; db.seats.forEach(s => { s.ready = false; if (s.user_id === R().dealer_id) s.sitout = false; });
  R().phase = 'playing'; R().round_no++; touch();
  if (isSpecial(R().dealer_id)) return settle();
  // nhà con xì dách / xì bàng: mở bài ngay, khỏi rút
  for (const s of db.seats) if (s.in_round && s.user_id !== R().dealer_id && isSpecial(s.user_id)) Object.assign(s, { status: 'stayed', revealed: true });
  advance();
}
function dealDue() {
  if (!R().ready_open || !betweenRounds() || R().dealer_offer || !seatOf(R().dealer_id)) return false;
  const cons = db.seats.filter(x => x.user_id !== R().dealer_id);
  return cons.every(x => x.ready) && cons.some(x => !x.sitout) && Date.now() - new Date(R().updated_at).getTime() >= DEAL_WAIT * 1000;
}
function nextDue() {
  if (R().ready_open || !betweenRounds() || db.seats.length < 2) return false;
  let wait = 3;
  if (R().phase === 'finished') {
    wait = NEXT_WAIT;
    // ván kết thúc ngay khi chia (xì dách / xì bàng): chừa thêm thời gian chiếu cảnh chia bài và mở bài
    const inR = db.seats.filter(x => x.in_round), special = x => (db.hands[x.user_id] || []).length === 2 && isSpecial(x.user_id);
    const d = inR.find(x => x.user_id === R().dealer_id);
    if ((d && special(d)) || inR.every(x => x === d || special(x))) wait += inR.length + 3;
  }
  return elapsed() >= wait;
}

/* ---------- quá giờ & bỏ phiếu xử thua ---------- */
const elapsed = () => (Date.now() - new Date(R().turn_since || Date.now()).getTime()) / 1000;
const openVote = () => db.vote && db.vote.status === 'open' ? db.vote : null;
function closeVote(st) { db.vote.status = st; db.vote.closed_at = new Date().toISOString(); }
function ledgerRow(uid, amt, res, ph, dh, round) {
  db.ledger.push({ id: ++db.ledgerSeq, round_no: round, dealer_id: R().dealer_id, player_id: uid, amount: amt, result: res,
    player_hand: ph, dealer_hand: dh, created_at: new Date().toISOString() });
}
function newVote(kind, target, eligible, bets, reason) {
  db.vote = { id: (db.vote ? db.vote.id : 0) + 1, kind, target_uid: target, round_no: R().round_no, reason, opened_at: new Date().toISOString(),
    eligible, bets, voters: {}, status: 'open', closed_at: null };
}
function applyVote(v) {
  const stale = v.kind !== 'dealer_cancel' && v.round_no !== R().round_no;
  if (stale) return closeVote('rejected');
  if (v.kind === 'player_timeout') {
    const s = seatOf(v.target_uid);
    if (!s || !s.in_round || s.result || R().phase !== 'playing') return closeVote('rejected');
    const bet = v.bets[v.target_uid];
    ledgerRow(v.target_uid, -bet, 'lose', 'Quá giờ, bị xử thua', '—', R().round_no);
    Object.assign(s, { result: 'lose', amount: -bet, status: 'stayed' });
    if (R().turn_uid === v.target_uid) advance();
    finishIfDone();
  } else if (v.kind === 'dealer_timeout') {
    if (R().phase !== 'dealer') return closeVote('rejected');
    db.seats.filter(x => x.in_round && x.user_id !== R().dealer_id && !x.result).forEach(x => {
      if (denInfo().dens.length) return check(x.user_id);   // ván có đền bài: tính theo luật đền
      const bet = v.bets[x.user_id] || x.bet || 10000;
      ledgerRow(x.user_id, bet, 'win', '—', 'Cái quá giờ, bị xử thua', R().round_no);
      Object.assign(x, { result: 'win', amount: bet, revealed: true });
    });
    finishIfDone();
  } else if (v.kind === 'dealer_cancel') {
    for (const uid of v.eligible) ledgerRow(uid, v.bets[uid], 'win', '—', 'Cái huỷ ván, bị xử thua', v.round_no);
  }
  touch(); closeVote('applied');
}
function evalVote(v) {
  const vals = Object.values(v.voters), yes = vals.filter(x => x).length, no = vals.length - yes, n = v.eligible.length;
  if (yes * 2 > n) applyVote(v); else if (no * 2 >= n) closeVote('rejected');
}
function expireVotes() {
  const v = openVote();
  if (v && (Date.now() - new Date(v.opened_at).getTime()) / 1000 > VOTE_LIFE) {
    const yes = Object.values(v.voters).filter(x => x).length;
    if (yes * 2 > v.eligible.length) applyVote(v); else closeVote('rejected');
  }
}
const isAdmin = u => !!(db.profiles[u] && db.profiles[u].is_admin);
const isMember = u => !!db.members[u] || isAdmin(u);
const OPEN_FNS = ['admin_list_users', 'admin_delete_user', 'room_status', 'enter_room', 'change_password', 'new_recovery_code', 'set_avatar', 'set_display_name'];
const A = {
  set_avatar(u, a) { if (!a.p_avatar || [...a.p_avatar].length > 8) fail('Avatar không hợp lệ'); db.profiles[u].avatar = a.p_avatar; },
  set_display_name(u, a) {
    const n = String(a.p_name || '').replace(/\s+/g, ' ').trim();
    if (n.length < 1 || n.length > 20) fail('Tên hiển thị dài 1–20 ký tự');
    db.profiles[u].display_name = n;
    const us = users.find(x => x.id === u); if (us) { us.display_name = n; saveUsers(); }
    touch();
  },
  join_room(u) {
    if (!seatOf(u)) db.seats.push({ user_id: u, joined_at: new Date().toISOString(), in_round: false, status: 'waiting', card_count: 0, bet: 10000, revealed: false, result: null, amount: null, ready: false });
    db.hands[u] = db.hands[u] || [];
    if (!R().dealer_id) { R().dealer_id = u; touch(); }
  },
  leave_room(u) {
    const s = seatOf(u);
    if (s && s.in_round && ['playing', 'dealer'].includes(R().phase)) fail('Đang giữa ván, chưa thể rời bàn');
    db.seats = db.seats.filter(x => x.user_id !== u); db.hands[u] = [];
    if (R().dealer_offer === u || R().dealer_id === u) { R().dealer_offer = null; touch(); }
    if (R().dealer_id === u) { R().dealer_id = db.seats[0] ? db.seats[0].user_id : null; touch(); }
    if (!db.seats.length) { R().phase = 'lobby'; touch(); }
  },
  set_dealer(u, a) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái hoặc admin được chuyển cái');
    if (!['lobby', 'finished'].includes(R().phase)) fail('Chỉ chuyển cái khi chưa chia bài');
    // chuyển cho người khác chỉ là lời mời: người đó bấm nhận thì mới đổi cái (p_uid rỗng = huỷ lời mời)
    if (!a.p_uid || a.p_uid === R().dealer_id) { R().dealer_offer = null; touch(); return; }
    if (!seatOf(a.p_uid)) fail('Người này chưa ngồi bàn');
    if (a.p_uid === u) { R().dealer_id = u; R().dealer_offer = null; }   // admin tự nhận
    else R().dealer_offer = a.p_uid;
    touch();
  },
  answer_dealer(u, a) {
    if (R().dealer_offer !== u || !seatOf(u)) fail('Không có lời mời làm cái');
    if (!['lobby', 'finished'].includes(R().phase)) fail('Chỉ chuyển cái khi chưa chia bài');
    const yes = a.p_accept === true, old = seatOf(R().dealer_id);
    if (yes) {
      if (R().ready_open) { if (old) old.ready = false; Object.assign(seatOf(u), { ready: true, sitout: false }); }
      R().dealer_id = u;
      if (R().ready_open) R().turn_since = new Date().toISOString();
    }
    R().dealer_offer = null; touch();
    A.send_message(u, { p_body: yes ? '👑 Mình nhận làm cái' : '🙅 Mình không nhận làm cái' });
  },
  new_round(u) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái mới được mở ván mới');
    openRound();
  },
  set_ready(u, a) {
    const s = seatOf(u);
    if (!s || !R().ready_open || !['lobby', 'finished'].includes(R().phase)) fail('Chưa mở ván mới');
    if (u === R().dealer_id) fail('Cái không cần bấm sẵn sàng');
    s.ready = a.p_ready !== false; if (s.ready) s.sitout = false;
    touch();   // mốc chờ trước khi tự chia bài
  },
  kick_player(u, a) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái mới được mời rời bàn');
    const s = seatOf(a.p_uid);
    if (!s || a.p_uid === R().dealer_id || a.p_uid === u) fail('Không mời người này rời bàn được');
    if (s.in_round && ['playing', 'dealer'].includes(R().phase)) fail('Người này đang giữa ván, chưa mời rời được');
    db.seats = db.seats.filter(x => x !== s); db.hands[a.p_uid] = [];
    if (R().dealer_offer === a.p_uid) R().dealer_offer = null;
    const nm = db.profiles[a.p_uid].display_name;
    db.messages.push({ id: ++db.msgSeq, user_id: u, body: '🚪 Mình mời ' + nm + ' rời bàn', kind: 'kick', target: a.p_uid, created_at: new Date().toISOString() });
    db.messages = db.messages.slice(-200);
    touch();
  },
  skip_unready(u, a) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái mới được bỏ qua nhà con');
    if (!R().ready_open || !['lobby', 'finished'].includes(R().phase)) fail('Chưa mở ván mới');
    const s = seatOf(a.p_uid);
    if (!s || s.user_id === R().dealer_id) fail('Không bỏ qua được người này');
    if (s.ready) fail('Người này đã sẵn sàng');
    s.ready = true; s.sitout = true; touch();
  },
  start_round(u) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái mới được chia bài');
    dealRound();
  },
  player_hit(u) {
    if (openVote() && openVote().target_uid === u) fail('Đang bỏ phiếu xử thua bạn');
    const s = seatOf(u);
    if (R().phase !== 'playing' || !s || !s.in_round || s.status !== 'playing' || u === R().dealer_id || R().turn_uid !== u) fail('Chưa đến lượt bạn');
    if (hand(db.hands[u]).t === 'bust') fail('Bạn đã quắc, không được rút thêm – hãy bấm Dằn');
    if (db.hands[u].length >= 5) fail('Đã đủ 5 lá, không rút thêm được');
    draw(u); const h = hand(db.hands[u]);
    return touch();   // quắc hoặc đủ 5 lá: không rút nữa, người chơi tự bấm Dằn (người khác vẫn thấy 'đang rút')
  },
  player_stay(u) {
    if (openVote() && openVote().target_uid === u) fail('Đang bỏ phiếu xử thua bạn');
    const s = seatOf(u);
    if (R().phase !== 'playing' || !s || !s.in_round || s.status !== 'playing' || u === R().dealer_id || R().turn_uid !== u) fail('Chưa đến lượt bạn');
    if (hand(db.hands[u]).t === 'low') fail('Cần ít nhất 16 điểm mới được dằn');
    s.status = 'stayed'; advance();
  },
  dealer_hit(u) {
    if (R().phase !== 'dealer' || u !== R().dealer_id) fail('Chưa đến lượt nhà cái');
    draw(u); if (hand(db.hands[u]).t === 'bust' || db.hands[u].length >= 5) settle();
  },
  dealer_check(u) {
    if (R().phase !== 'dealer' || u !== R().dealer_id) fail('Chưa đến lượt nhà cái');
    if (hand(db.hands[u]).t === 'low') fail('Nhà cái cần ít nhất 16 điểm để xét bài');
    settle();
  },
  dealer_check_one(u, a) {
    if (R().phase !== 'dealer' || u !== R().dealer_id) fail('Chưa đến lượt nhà cái');
    if (hand(db.hands[u]).t === 'low') fail('Nhà cái cần ít nhất 16 điểm để xét bài');
    const t = seatOf(a.p_uid);
    if (!t || !t.in_round || t.user_id === u || t.result) fail('Người này không cần xét');
    check(a.p_uid); finishIfDone();
  },
  send_message(u, a) {
    const b = String(a.p_body || '').trim();
    if (!b || b.length > 300) fail('Tin nhắn không hợp lệ');
    db.messages.push({ id: ++db.msgSeq, user_id: u, body: b, kind: 'chat', target: null, created_at: new Date().toISOString() });
    db.messages = db.messages.slice(-200);
  },
  room_status(u) { return { ret: { member: isMember(u) } }; },
  enter_room(u, a) {
    const key = 'room:' + u;
    if (tooMany(key)) fail('Nhập sai quá nhiều lần, đợi vài phút rồi thử lại');
    if (String(a.p_id || '').trim().toLowerCase() !== db.roomAccess.id.toLowerCase() || String(a.p_pass || '') !== db.roomAccess.password) { failed(key); fail('ID phòng hoặc mật khẩu phòng không đúng'); }
    db.members[u] = true;
  },
  admin_list_users(u) {
    if (!isAdmin(u)) fail('Chỉ admin được quản lý tài khoản');
    return { ret: users.map(x => ({ id: x.id, name: db.profiles[x.id] ? db.profiles[x.id].display_name : x.display_name, login: x.username || x.email, is_admin: !!x.is_admin })) };
  },
  admin_delete_user(u, a) {
    if (!isAdmin(u)) fail('Chỉ admin được xóa tài khoản');
    const id = a.p_uid, t = users.find(x => x.id === id);
    if (!t) fail('Không tìm thấy tài khoản');
    if (id === u) fail('Không thể tự xóa tài khoản của mình');
    if (t.is_admin) fail('Không xóa được tài khoản admin');
    const s = seatOf(id);
    if (s && s.in_round && ['playing', 'dealer'].includes(R().phase)) fail('Đang giữa ván, chưa thể xóa người này');
    users.splice(users.indexOf(t), 1); saveUsers();
    delete db.profiles[id]; delete db.hands[id]; delete db.members[id];
    db.seats = db.seats.filter(x => x.user_id !== id);
    db.ledger = db.ledger.filter(l => l.dealer_id !== id && l.player_id !== id);
    for (const k in db.tokens) if (db.tokens[k] === id) delete db.tokens[k];
    if (R().dealer_id === id) R().dealer_id = db.seats[0] ? db.seats[0].user_id : null;
    if (!db.seats.length) { R().phase = 'lobby'; R().ready_open = false; }
    touch();
  },
  get_room_access(u) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái hoặc admin được xem');
    return { ret: db.roomAccess };
  },
  set_room_access(u, a) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái hoặc admin được đổi thông tin phòng');
    const id = String(a.p_id || '').trim(), pw = String(a.p_pass || '');
    if (!/^[A-Za-z0-9_-]{3,20}$/.test(id)) fail('ID phòng 3–20 ký tự: chữ, số, - hoặc _');
    if (pw.length < 4 || pw.length > 30) fail('Mật khẩu phòng 4–30 ký tự');
    db.roomAccess = { id, password: pw };
    fs.writeFileSync(path.join(__dirname, 'room-access.txt'), 'ID phòng: ' + id + '\nMật khẩu phòng: ' + pw + '\n');
  },
  new_recovery_code(u, a) {
    const me = users.find(x => x.id === u);
    if (!me || !checkPw(me, String(a.p_password || ''))) fail('Mật khẩu không đúng');
    const code = newCode(); me.rc_hash = hashCode(code); saveUsers(); return { ret: { code } };
  },
  create_player(u, a) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái hoặc admin được tạo tài khoản');
    const email = String(a.p_email || '').trim().toLowerCase(), name = String(a.p_name || '').trim(), pw = String(a.p_password || '');
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) fail('Email không hợp lệ');
    if (!name || name.length > 20) fail('Tên hiển thị 1–20 ký tự');
    if (pw.length < 8) fail('Mật khẩu tối thiểu 8 ký tự');
    if (users.some(x => x.email.toLowerCase() === email)) fail('Email này đã có tài khoản');
    const id = crypto.randomUUID();
    const nu = { id, email, username: email.split('@')[0], display_name: name, is_admin: false, avatar: AVATARS[crypto.randomInt(AVATARS.length)] };
    setPw(nu, pw); users.push(nu); saveUsers(); db.members[id] = true;
    db.profiles[id] = { id, display_name: name, avatar: users[users.length - 1].avatar, is_admin: false, created_at: new Date().toISOString() };
  },
  change_password(u, a) {
    const me = users.find(x => x.id === u), np = String(a.p_new || '');
    if (!me || !checkPw(me, String(a.p_old || ''))) fail('Mật khẩu hiện tại không đúng');
    if (np.length < 8) fail('Mật khẩu mới tối thiểu 8 ký tự');
    if (np === a.p_old) fail('Mật khẩu mới phải khác mật khẩu cũ');
    setPw(me, np); saveUsers();
  },
  say_bubble(u, a) {
    const OK = ["Mời cái xơi 🍽️", "Oắc rồi, hốt dùm 😭", "Dằn dơ xíu thử xem sao 😏", "Cái ơi, nhẹ tay thôi 🙏", "Hôm nay tui đỏ lắm 🔥", "Xì dách là chuyện nhỏ 😎", "Run quá, tay đổ mồ hôi 😰", "Đừng nhìn tui, tui không gian lận 🙈", "Cái ăn gian rồi! 🕵️", "Cho tui xin thêm 1 lá nữa 🥺", "Bài đẹp quá, tha cho tui đi 😇", "Ván này ăn đậm nha 💰", "Hồi hộp quá trời ơi 💓", "Ai thắng tui đãi trà sữa 🧋", "Cái xét nhẹ nhàng thôi nha 🥹", "Quắc rồi hả? Hú hồn 😂", "Để tui suy nghĩ chút 🤔", "Mở bài đi, đừng hù tui 👻", "Tiền bạc là phù du 💸", "Xin phép được thắng 🙏", "Tui dằn đây, không run đâu 💪", "Cái mà quắc là tui cười 3 ngày 🤣", "Bài này mà thua tui đổi nghề 😤", "Cho tui mượn may mắn với 🍀"];
    if (!OK.includes(a.p_text)) fail('Câu này không có trong danh sách');
    if (!seatOf(u)) fail('Bạn chưa ngồi bàn');
    db.messages.push({ id: ++db.msgSeq, user_id: u, body: a.p_text, kind: 'bubble', target: null, created_at: new Date().toISOString() });
    db.messages = db.messages.slice(-200);
  },
  nudge(u, a) {
    const L = ['Nhanh đi rồi quát!', 'Sao lâu quá vậy?', 'Nghĩ gì mà lâu thế, dằn đi!', 'Quát rồi mà suy nghĩ cho lâu...', 'Ngủ gật hả bạn ơi?', 'Mau lên, tui đói bụng rồi!'];
    if (!seatOf(u)) fail('Bạn chưa ngồi bàn');
    if (db.messages.some(m => m.user_id === u && m.kind === 'nudge' && Date.now() - new Date(m.created_at).getTime() < 3000)) fail('Giục từ từ thôi, đợi vài giây');
    db.messages.push({ id: ++db.msgSeq, user_id: u, body: L[crypto.randomInt(L.length)], kind: 'nudge', target: a.p_uid, created_at: new Date().toISOString() });
    db.messages = db.messages.slice(-200);
  },
  dealer_skip(u) {
    if (u !== R().dealer_id) fail('Chỉ nhà cái được bỏ qua');
    if (R().phase !== 'playing' || !R().turn_uid || R().turn_uid === u) fail('Không có ai để bỏ qua');
    if (elapsed() < TURN_LIMIT) fail('Chưa quá giờ, hãy đợi thêm ' + Math.ceil(TURN_LIMIT - elapsed()) + ' giây');
    const t = seatOf(R().turn_uid);
    if (hand(db.hands[t.user_id]).t === 'low') fail('Người này chưa đủ 16 điểm – hệ thống đang rút tự động');
    t.status = 'stayed'; advance();
  },
  dealer_forfeit(u) {
    if (u !== R().dealer_id) fail('Chỉ nhà cái được đề nghị xử thua');
    if (R().phase !== 'playing' || !R().turn_uid || R().turn_uid === u) fail('Không có ai để xử thua');
    if (elapsed() < TURN_LIMIT) fail('Chưa quá giờ, hãy đợi thêm ' + Math.ceil(TURN_LIMIT - elapsed()) + ' giây');
    if (openVote()) fail('Đang có phiếu bầu khác');
    const t = R().turn_uid, el = db.seats.filter(x => x.in_round && x.user_id !== t).map(x => x.user_id), bets = {};
    db.seats.forEach(x => bets[x.user_id] = x.bet || 10000);
    newVote('player_timeout', t, el, bets, 'quá giờ rút bài');
    db.vote.voters[u] = true; evalVote(db.vote);
  },
  cast_vote(u, a) {
    const v = openVote(); if (!v) fail('Không có phiếu bầu nào');
    if (!v.eligible.includes(u)) fail('Bạn không có quyền bỏ phiếu này');
    if (u in v.voters) fail('Bạn đã bỏ phiếu rồi');
    v.voters[u] = !!a.p_vote; evalVote(v);
  },
  tick(u) {
    if (!seatOf(u)) return false;
    const before = db.vote && db.vote.status, bid = db.vote && db.vote.id;
    expireVotes();
    // mời sẵn sàng quá giờ: nhà con chưa bấm thì nghỉ ván này (chỉ khi đã có ít nhất 1 nhà con sẵn sàng)
    if (R().ready_open && ['lobby', 'finished'].includes(R().phase) && elapsed() >= READY_LIMIT) {
      const cons = db.seats.filter(x => x.user_id !== R().dealer_id), late = cons.filter(x => !x.ready);
      if (late.length && cons.some(x => x.ready && !x.sitout)) {
        late.forEach(x => { x.ready = true; x.sitout = true; }); touch(); changed(); return true;
      }
    }
    const tried = db.vote && db.vote.kind === 'dealer_timeout' && db.vote.round_no === R().round_no
      && Date.now() - new Date(db.vote.closed_at || Date.now()).getTime() < 60000;
    if (!openVote() && !tried && R().phase === 'dealer' && elapsed() >= DEALER_LIMIT) {
      const el = db.seats.filter(x => x.in_round && x.user_id !== R().dealer_id && !x.result).map(x => x.user_id), bets = {};
      db.seats.forEach(x => bets[x.user_id] = x.bet || 10000);
      if (el.length) newVote('dealer_timeout', R().dealer_id, el, bets, 'nhà cái để chờ quá lâu');
    }
    // nhà con đã sẵn sàng hết: tự chia bài
    if (dealDue()) { dealRound(); return true; }
    // ván xong (hoặc đang chờ): tự mở ván mới
    if (nextDue()) { openRound(); return true; }
    // quá giờ mà chưa đủ 16: tự rút từng lá (cách nhau ít nhất 2 giây) cho tới khi đủ
    let drew = false;
    const t = R().phase === 'playing' && !openVote() && R().turn_uid !== R().dealer_id && seatOf(R().turn_uid);
    if (t && t.status === 'playing' && elapsed() >= TURN_LIMIT && Date.now() - new Date(R().updated_at).getTime() >= 2000
        && db.hands[t.user_id].length < 5 && hand(db.hands[t.user_id]).t === 'low') { draw(t.user_id); touch(); drew = true; }
    // đã đủ điểm mà vẫn chờ thêm AUTO_STAY giây (tính từ lúc hết giờ hoặc lá rút gần nhất) thì tự dằn
    if (!drew && t && t.status === 'playing' && elapsed() >= TURN_LIMIT + AUTO_STAY
        && Date.now() - new Date(R().updated_at).getTime() >= AUTO_STAY * 1000 && hand(db.hands[t.user_id]).t !== 'low') {
      t.status = 'stayed'; A.send_message(t.user_id, { p_body: '⏰ Tự động bỏ qua do chờ lâu' }); advance(); drew = true;
    }
    return drew || !!(db.vote && (db.vote.status !== before || db.vote.id !== bid));
  },
  reset_round(u) {
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái hoặc admin được huỷ ván');
    if (openVote() && openVote().kind !== 'dealer_cancel') closeVote('rejected');
    if (['playing', 'dealer'].includes(R().phase)) A.send_message(u, { p_body: '🛑 Mình vừa huỷ ván đang chơi' });
    if (u === R().dealer_id && ['playing', 'dealer'].includes(R().phase)) {
      const el = db.seats.filter(x => x.in_round && x.user_id !== u && !x.result).map(x => x.user_id), bets = {};
      db.seats.forEach(x => bets[x.user_id] = x.bet || 10000);
      if (el.length) newVote('dealer_cancel', u, el, bets, 'nhà cái tự huỷ ván');
    }
    db.seats.forEach(s => Object.assign(s, { in_round: false, status: 'waiting', card_count: 0, revealed: false, result: null, amount: null }));
    for (const k in db.hands) db.hands[k] = [];
    R().phase = 'lobby'; R().turn_uid = null; R().ready_open = false; touch();
  },
  set_bet(u, a) {
    if (!['lobby', 'finished'].includes(R().phase)) fail('Chỉ đổi mức cược khi chưa chia bài');
    if (![10000, 20000, 30000, 40000, 50000].includes(Number(a.p_bet))) fail('Mức cược chỉ gồm 10k, 20k, 30k, 40k, 50k');
    const s = seatOf(u); if (!s) fail('Bạn chưa ngồi bàn');
    s.bet = Number(a.p_bet);
  },
  set_direction(u, a) {
    if (!['cw', 'ccw'].includes(a.p_dir)) fail('Chiều không hợp lệ');
    if (!(u === R().dealer_id || isAdmin(u))) fail('Chỉ nhà cái được chọn chiều');
    if (!['lobby', 'finished'].includes(R().phase)) fail('Chỉ đổi chiều khi chưa chia bài');
    R().direction = a.p_dir; touch();
  }
};

/* ---------- đọc bảng (mô phỏng RLS + view) ---------- */
function table(name, uid) {
  switch (name) {
    case 'profiles': return Object.values(db.profiles);
    case 'room': return [db.room];
    case 'config': return [db.config];
    case 'votes': return db.vote ? [db.vote] : [];
    case 'seats': return db.seats;
    case 'ledger': return db.ledger;
    case 'messages': return db.messages;
    case 'hands': return Object.entries(db.hands).filter(([k]) => k === uid || (seatOf(k) && seatOf(k).revealed)).map(([k, c]) => ({ user_id: k, cards: c }));
    case 'pair_balances': {
      const m = {};
      for (const l of db.ledger) {
        const a = l.player_id + '|' + l.dealer_id, b = l.dealer_id + '|' + l.player_id;
        m[a] = (m[a] || 0) + l.amount; m[b] = (m[b] || 0) - l.amount;
      }
      return Object.entries(m).map(([k, net]) => { const [user_id, other_id] = k.split('|'); return { user_id, other_id, net }; });
    }
    case 'dealer_revenue': {
      const m = {};
      for (const l of db.ledger) { m[l.dealer_id] = m[l.dealer_id] || { user_id: l.dealer_id, revenue: 0, rds: new Set() }; m[l.dealer_id].revenue -= l.amount; m[l.dealer_id].rds.add(l.round_no); }
      return Object.values(m).map(x => ({ user_id: x.user_id, revenue: x.revenue, rounds: x.rds.size }));
    }
  }
  return null;
}

/* ---------- SSE / presence / broadcast ---------- */
const clients = new Map(); // cid -> res
const presence = {};       // channel -> { key: {cid,state} }
const sendTo = (res, obj) => res.write('data: ' + JSON.stringify(obj) + '\n\n');
const broadcastAll = (obj, exceptCid) => { for (const [cid, res] of clients) if (cid !== exceptCid) sendTo(res, obj); };
const pState = ch => Object.fromEntries(Object.entries(presence[ch] || {}).map(([k, v]) => [k, [v.state]]));
const pushPresence = ch => broadcastAll({ type: 'presence', channel: ch, state: pState(ch) });
const changed = () => { save(); broadcastAll({ type: 'change' }); };

/* ---------- HTTP ---------- */
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css', '.json': 'application/json', '.jpg': 'image/jpeg', '.png': 'image/png', '.md': 'text/plain; charset=utf-8', '.sql': 'text/plain; charset=utf-8' };
const json = (res, code, obj) => { res.writeHead(code, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(obj)); };
const body = req => new Promise(r => { let d = ''; req.on('data', c => d += c); req.on('end', () => { try { r(JSON.parse(d || '{}')); } catch (e) { r({}); } }); });
const authUid = (req, url) => {
  const t = (req.headers.authorization || '').replace('Bearer ', '') || url.searchParams.get('token');
  return db.tokens[t] || null;
};

http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  if (url.pathname.startsWith('/api/')) {
    const p = url.pathname.slice(5), uid = authUid(req, url);
    try {
      if (p === 'ping') return json(res, 200, { ok: true });
      if (p === 'login') {
        const b = await body(req), key = 'login:' + String(b.email || '').toLowerCase();
        if (tooMany(key)) return json(res, 429, { message: 'Thử sai quá nhiều lần, đợi vài phút rồi thử lại' });
        const u = findUser(b.email);
        if (!u || !checkPw(u, String(b.password || ''))) { failed(key); return json(res, 400, { message: 'Sai tên đăng nhập hoặc mật khẩu' }); }
        if (!u.pw_hash) { setPw(u, String(b.password)); saveUsers(); }
        const token = crypto.randomBytes(24).toString('hex'); db.tokens[token] = u.id; save();
        return json(res, 200, { token, user: { id: u.id } });
      }
      if (p === 'register') {
        const b = await body(req), un = String(b.username || '').trim().toLowerCase(), name = String(b.display_name || '').trim() || un, pw = String(b.password || '');
        if (!/^[a-z0-9_.]{3,20}$/.test(un)) return json(res, 400, { message: 'Tên đăng nhập 3–20 ký tự: chữ thường, số, _ hoặc .' });
        if (name.length > 20) return json(res, 400, { message: 'Tên hiển thị tối đa 20 ký tự' });
        if (pw.length < 8) return json(res, 400, { message: 'Mật khẩu tối thiểu 8 ký tự' });
        if (findUser(un)) return json(res, 400, { message: 'Tên đăng nhập đã có người dùng' });
        const id = crypto.randomUUID(), code = newCode();
        const nu = { id, username: un, display_name: name, is_admin: false, avatar: AVATARS[crypto.randomInt(AVATARS.length)], rc_hash: hashCode(code) };
        setPw(nu, pw); users.push(nu); saveUsers();
        db.profiles[id] = { id, display_name: name, avatar: nu.avatar, is_admin: false, created_at: new Date().toISOString() };
        const token = crypto.randomBytes(24).toString('hex'); db.tokens[token] = id; save();
        return json(res, 200, { token, user: { id }, recovery_code: code });
      }
      if (p === 'reset_password') {
        const b = await body(req), un = String(b.username || '').trim().toLowerCase(), key = 'reset:' + un;
        if (tooMany(key)) return json(res, 429, { message: 'Thử sai quá nhiều lần, đợi vài phút rồi thử lại' });
        const u = findUser(un), pw = String(b.new_password || '');
        if (pw.length < 8) return json(res, 400, { message: 'Mật khẩu mới tối thiểu 8 ký tự' });
        if (!u || !u.rc_hash || u.rc_hash !== hashCode(b.code)) { failed(key); return json(res, 400, { message: 'Tên đăng nhập hoặc mã khôi phục không đúng' }); }
        setPw(u, pw); const code = newCode(); u.rc_hash = hashCode(code); saveUsers();
        for (const t in db.tokens) if (db.tokens[t] === u.id) delete db.tokens[t];   // đăng xuất mọi thiết bị
        save(); return json(res, 200, { recovery_code: code });
      }
      if (p === 'me') return uid ? json(res, 200, { user: { id: uid } }) : json(res, 401, { message: 'Chưa đăng nhập' });
      if (p === 'events') {
        const cid = url.searchParams.get('cid');
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', Connection: 'keep-alive' });
        res.write(': hi\n\n'); clients.set(cid, res);
        req.on('close', () => {
          clients.delete(cid);
          for (const ch in presence) for (const k in presence[ch]) if (presence[ch][k].cid === cid) { delete presence[ch][k]; pushPresence(ch); }
        });
        return;
      }
      if (!uid) return json(res, 401, { message: 'Chưa đăng nhập' });
      if (p.startsWith('table/')) {
        if (!isMember(uid)) return json(res, 403, { message: 'Bạn chưa vào phòng' });
        let rows = table(p.slice(6), uid); if (!rows) return json(res, 404, { message: 'Không có bảng' });
        const o = url.searchParams.get('order'), asc = url.searchParams.get('asc') !== '0', lim = +url.searchParams.get('limit');
        if (o) rows = [...rows].sort((a, b) => (a[o] > b[o] ? 1 : a[o] < b[o] ? -1 : 0) * (asc ? 1 : -1));
        if (lim) rows = rows.slice(0, lim);
        return json(res, 200, rows);
      }
      if (p.startsWith('rpc/')) {
        const fname = p.slice(4), fn = A[fname]; if (!fn) return json(res, 404, { message: 'Không có hàm' });
        if (!OPEN_FNS.includes(fname) && !isMember(uid)) return json(res, 403, { message: 'Bạn chưa vào phòng' });
        const b = await body(req);
        let r; try { r = fn(uid, b); } catch (e) { return json(res, 400, { message: e.message }); }
        if (r && r.ret !== undefined) return json(res, 200, r.ret);
        if (r !== false) changed(); return json(res, 200, {});
      }
      if ((p === 'presence' || p === 'broadcast') && !isMember(uid)) return json(res, 403, { message: 'Bạn chưa vào phòng' });
      if (p === 'presence') {
        const b = await body(req); presence[b.channel] = presence[b.channel] || {};
        if (b.state) presence[b.channel][b.key] = { cid: b.cid, state: b.state }; else delete presence[b.channel][b.key];
        pushPresence(b.channel); return json(res, 200, {});
      }
      if (p === 'broadcast') {
        const b = await body(req); broadcastAll({ type: 'bc', channel: b.channel, event: b.event, payload: b.payload }, b.cid);
        return json(res, 200, {});
      }
      return json(res, 404, { message: 'Không tồn tại' });
    } catch (e) { return json(res, 500, { message: e.message }); }
  }
  // file tĩnh
  let f = path.normalize(path.join(ROOT, decodeURIComponent(url.pathname === '/' ? '/index.html' : url.pathname)));
  if (!f.startsWith(ROOT) || f.startsWith(__dirname + path.sep) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end('Not found'); }
  res.writeHead(200, { 'Content-Type': MIME[path.extname(f)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
  fs.createReadStream(f).pipe(res);
}).listen(PORT, HOST, () => {
  console.log(`Tính Nhẩm LOCAL chạy tại http://${HOST === '0.0.0.0' ? 'localhost' : HOST}:${PORT}`);
  console.log('Phòng chơi: ID "' + db.roomAccess.id + '" – mật khẩu xem ở local/room-access.txt');
});
