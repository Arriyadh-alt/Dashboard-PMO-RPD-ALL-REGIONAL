"use strict";
(function () {
  const cfg = () => window.RPD_SUPABASE_CONFIG || { url: "", anonKey: "", defaultEmailDomain: "rpd.local" };
  const isEnabled = () => Boolean(cfg().url && cfg().anonKey);

  let session = null; // { accessToken, refreshToken, profile }

  function headers(auth) {
    const c = cfg();
    const h = { apikey: c.anonKey, "Content-Type": "application/json" };
    h.Authorization = "Bearer " + (auth && session ? session.accessToken : c.anonKey);
    return h;
  }

  async function fetchPublicSummary() {
    const c = cfg();
    const res = await fetch(c.url.replace(/\/$/, "") + "/rest/v1/public_summary_cache?id=eq.1&select=payload", {
      headers: headers(false),
      cache: "no-store",
    });
    if (!res.ok) throw new Error("Gagal memuat summary live dari Supabase.");
    const rows = await res.json();
    if (!Array.isArray(rows) || !rows.length || !rows[0].payload || !rows[0].payload.totals) {
      return null;
    }
    return rows[0].payload;
  }

  async function refreshSession() {
    const activeSession = session;
    if (!activeSession || !activeSession.refreshToken) return false;
    const c = cfg();
    const res = await fetch(c.url.replace(/\/$/, "") + "/auth/v1/token?grant_type=refresh_token", {
      method: "POST",
      headers: { apikey: c.anonKey, "Content-Type": "application/json" },
      body: JSON.stringify({ refresh_token: activeSession.refreshToken }),
    });
    if (!res.ok || session !== activeSession) return false;
    const data = await res.json();
    if (!data || !data.access_token || session !== activeSession) return false;
    activeSession.accessToken = data.access_token;
    if (data.refresh_token) activeSession.refreshToken = data.refresh_token;
    return true;
  }

  async function rpc(fnName, params, retried) {
    const c = cfg();
    const res = await fetch(c.url.replace(/\/$/, "") + "/rest/v1/rpc/" + fnName, {
      method: "POST",
      headers: headers(true),
      body: JSON.stringify(params || {}),
    });
    if (res.status === 401 && !retried && session && session.refreshToken) {
      const refreshed = await refreshSession();
      if (refreshed) return rpc(fnName, params, true);
    }
    if (!res.ok) {
      let msg = "Gagal mengambil data live (" + res.status + ").";
      try {
        const err = await res.json();
        if (err && err.message) msg = err.message;
      } catch {}
      throw new Error(msg);
    }
    return res.json();
  }

  async function signIn(account, password) {
    const c = cfg();
    const raw = String(account || "").trim().toLowerCase();
    const cleanId = raw.replace(/^\.+\/+/, "").replace(/[^a-z0-9._-]/g, "");
    const email = raw.includes("@") ? raw : cleanId + "@" + (c.defaultEmailDomain || "rpd.local");
    const res = await fetch(c.url.replace(/\/$/, "") + "/auth/v1/token?grant_type=password", {
      method: "POST",
      headers: { apikey: c.anonKey, "Content-Type": "application/json" },
      body: JSON.stringify({ email, password: String(password || "").trim() }),
    });
    if (!res.ok) throw new Error("Akun atau kata sandi tidak cocok.");
    const authData = await res.json();
    session = { accessToken: authData.access_token, refreshToken: authData.refresh_token, profile: null };
    try {
      const profile = await rpc("get_my_profile", {});
      session.profile = profile;
      return profile;
    } catch (err) {
      session = null;
      throw err;
    }
  }

  function signOut() {
    session = null;
  }

  function getSession() {
    return session;
  }

  window.RPDLive = {
    isEnabled,
    fetchPublicSummary,
    rpc,
    signIn,
    signOut,
    getSession,
  };
})();
