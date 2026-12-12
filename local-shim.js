// Giả lập phần API Supabase mà game dùng, nói chuyện với local/server.js.
// Chỉ được dùng khi config.js chưa điền Supabase và trang đang chạy trên máy chủ local.
(function () {
  const TKEY = 'xdl_token';
  const cid = Math.random().toString(36).slice(2);
  let token = sessionStorage.getItem(TKEY), es = null;
  const authCbs = [], channels = [];

  const api = async (path, opt = {}) => {
    let r;
    try {
      r = await fetch('/api/' + path, {
        method: opt.body !== undefined ? 'POST' : 'GET',
        headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + (token || '') },
        body: opt.body !== undefined ? JSON.stringify(opt.body) : undefined
      });
    } catch (e) { return { data: null, error: { message: 'Mất kết nối máy chủ, thử lại sau giây lát' } }; }
    let j = {}; try { j = await r.json(); } catch (e) {}
    if (r.status === 401 && token && path !== 'login') { // phiên hết hạn (server khởi động lại)
      token = null; sessionStorage.removeItem(TKEY); location.reload();
    }
    return r.ok ? { data: j, error: null } : { data: null, error: { message: j.message || 'Lỗi' } };
  };

  function ensureSSE() {
    if (es) return;
    es = new EventSource('/api/events?cid=' + cid + '&token=' + (token || ''));
    es.onopen = () => channels.forEach(ch => ch.handlers.forEach(h => h.type === 'postgres_changes' && h.cb({}))); // nạp lại sau khi nối lại
    es.onmessage = e => {
      const m = JSON.parse(e.data);
      for (const ch of channels) {
        for (const h of ch.handlers) {
          if (m.type === 'change' && h.type === 'postgres_changes') h.cb({});
          else if (m.type === 'presence' && h.type === 'presence' && m.channel === ch.name) { ch.pstate = m.state; h.cb({}); }
          else if (m.type === 'bc' && h.type === 'broadcast' && m.channel === ch.name && h.filter.event === m.event) h.cb({ payload: m.payload });
        }
      }
    };
  }

  const session = () => (token ? { user: { id: null } } : null);
  const getSession = async () => {
    if (!token) return { data: { session: null } };
    const { data } = await api('me');
    if (!data) { token = null; sessionStorage.removeItem(TKEY); return { data: { session: null } }; }
    return { data: { session: { user: data.user } } };
  };

  function query(t) {
    const q = { order: null, asc: true, limit: 0, one: false };
    const run = async () => {
      const p = new URLSearchParams();
      if (q.order) { p.set('order', q.order); p.set('asc', q.asc ? '1' : '0'); }
      if (q.limit) p.set('limit', q.limit);
      const r = await api('table/' + t + '?' + p);
      if (q.one && r.data) r.data = r.data[0];
      return r;
    };
    const o = {
      select() { return o; },
      order(c, opt) { q.order = c; q.asc = !(opt && opt.ascending === false); return o; },
      limit(n) { q.limit = n; return o; },
      single() { q.one = true; return o; },
      then(a, b) { return run().then(a, b); }
    };
    return o;
  }

  window.XD_LOCAL = {
    createClient() {
      return {
        auth: {
          async signInWithPassword({ email, password }) {
            const r = await api('login', { body: { email, password } });
            if (r.error) return { error: r.error };
            token = r.data.token; sessionStorage.setItem(TKEY, token);
            authCbs.forEach(cb => cb('SIGNED_IN', { user: r.data.user }));
            return { error: null };
          },
          async signUp({ username, display_name, password }) {
            const r = await api('register', { body: { username, display_name, password } });
            if (r.error) return { error: r.error };
            token = r.data.token; sessionStorage.setItem(TKEY, token);
            authCbs.forEach(cb => cb('SIGNED_IN', { user: r.data.user }));
            return { error: null, data: { recovery_code: r.data.recovery_code } };
          },
          async resetWithCode({ username, code, new_password }) {
            const r = await api('reset_password', { body: { username, code, new_password } });
            return r.error ? { error: r.error } : { error: null, data: r.data };
          },
          getSession,
          onAuthStateChange(cb) {
            authCbs.push(cb);
            getSession().then(({ data }) => cb('INITIAL_SESSION', data.session));
            return { data: { subscription: { unsubscribe() {} } } };
          },
          async signOut() {
            token = null; sessionStorage.removeItem(TKEY);
            authCbs.forEach(cb => cb('SIGNED_OUT', null));
            return { error: null };
          }
        },
        from: query,
        rpc: (name, args) => api('rpc/' + name, { body: args || {} }),
        channel(name, opts) {
          const key = opts && opts.config && opts.config.presence && opts.config.presence.key;
          const ch = {
            name, handlers: [], pstate: {},
            on(type, filter, cb) { ch.handlers.push({ type, filter, cb }); return ch; },
            subscribe(cb) {
              if (!channels.includes(ch)) channels.push(ch);
              ensureSSE();
              setTimeout(() => cb && cb('SUBSCRIBED'), 100);
              return ch;
            },
            async track(state) { return api('presence', { body: { channel: name, key, cid, state } }); },
            async untrack() { return api('presence', { body: { channel: name, key, cid, state: null } }); },
            send(m) { return api('broadcast', { body: { channel: name, cid, event: m.event, payload: m.payload } }); },
            presenceState() { return ch.pstate; }
          };
          return ch;
        },
        async removeChannel(ch) { const i = channels.indexOf(ch); if (i >= 0) channels.splice(i, 1); }
      };
    }
  };
})();
