import { supabase } from "./supabaseClient.js";

export async function getAuthSession() {
  const { data, error } = await supabase.auth.getSession();

  if (error) {
    console.error("Erro ao verificar sessão do Supabase:", error);
    return null;
  }

  return data.session ?? null;
}

export async function getCurrentAuthUser() {
  const session = await getAuthSession();

  return session?.user ?? null;
}

export async function getVerifiedAuthSession() {
  try {
    const { data, error } = await supabase.auth.getSession();
    if (error) return { session: null, user: null, error };
    const session = data?.session;
    if (!session?.access_token || !session.user?.id) {
      return { session: null, user: null, error: { code: "session_missing" } };
    }
    if (!Number.isFinite(session.expires_at) || session.expires_at * 1000 <= Date.now()) {
      return { session: null, user: null, error: { code: "session_expired" } };
    }
    const verified = await supabase.auth.getUser(session.access_token);
    if (verified.error) return { session: null, user: null, error: verified.error };
    if (!verified.data?.user || verified.data.user.id !== session.user.id || verified.data.user.is_anonymous) {
      return { session: null, user: null, error: { code: "session_invalid" } };
    }
    return { session, user: verified.data.user, error: null };
  } catch {
    return { session: null, user: null, error: { code: "verification_unavailable" } };
  }
}

export async function signInWithEmailPassword(email, password) {
  return supabase.auth.signInWithPassword({
    email,
    password,
  });
}

export async function signOutAuth() {
  const { error } = await supabase.auth.signOut();

  if (error) {
    console.error("Erro ao sair do Supabase:", error);
  }

  return { error };
}

export function onAuthSessionChange(callback) {
  const { data } = supabase.auth.onAuthStateChange((_event, session) => {
    callback(session ?? null);
  });

  return () => {
    data.subscription.unsubscribe();
  };
}
