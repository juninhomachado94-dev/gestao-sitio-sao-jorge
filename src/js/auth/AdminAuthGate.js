import { createAuthShell, createAuthField, createLoadingScreen, showAuthError } from "./AuthGate.js";
import { adminAuthConfig } from "../config/adminAuthConfig.js";
import { getVerifiedAuthSession, onAuthSessionChange, signInWithEmailPassword, signOutAuth } from "../../services/authService.js";
import { enableAdminSessionProtection, beginAdminSession, endAdminSession } from "../../services/adminSessionScope.js";

// This gate is intentionally not connected to app.js until the real UID is validated.
export function createAdminAuthGate({ createProtectedApp }) {
  const root = document.createElement("div");
  root.className = "auth-gate";
  let protectedApp = null;
  let version = 0;
  let expiryTimer = null;
  let hadAccess = false;
  let loginBusy = false;
  let disposed = false;
  let logoutLocked = false;
  const configured = adminAuthConfig.enabled === true
    && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(adminAuthConfig.authorizedUid ?? "");

  function removeProtectedApp() {
    clearTimeout(expiryTimer);
    endAdminSession();
    protectedApp?.dispose?.();
    protectedApp?.remove();
    protectedApp = null;
  }

  function showLogin(message = "") {
    removeProtectedApp();
    const form = createAuthShell({
      eyebrow: "Acesso restrito", title: "Entrar no sistema",
      description: "Informe seu email e senha para acessar a gestão do Sítio São Jorge.", buttonLabel: "Entrar",
    });
    const email = createAuthField("Email", "email", "email");
    const password = createAuthField("Senha", "password", "senha");
    form.fields.append(email.wrapper, password.wrapper);
    if (message) showAuthError(form.error, message);
    form.button.disabled = !configured;
    form.element.addEventListener("submit", async (event) => {
      event.preventDefault();
      if (!configured || loginBusy) return;
      if (!email.input.value.trim() || !password.input.value) {
        showAuthError(form.error, "Preencha email e senha.");
        return;
      }
      loginBusy = true;
      form.button.disabled = true;
      form.button.textContent = "Entrando...";
      form.error.hidden = true;
      try {
        const result = await signInWithEmailPassword(email.input.value.trim().toLowerCase(), password.input.value);
        password.input.value = "";
        if (result.error || !result.data?.session) {
          showAuthError(form.error, result.error?.code === "invalid_credentials"
            ? "Email ou senha incorretos." : "Não foi possível entrar. Confira sua conexão e tente novamente.");
          return;
        }
        logoutLocked = false;
        await verifyAccess();
      } catch {
        showAuthError(form.error, "Não foi possível entrar. Confira sua conexão e tente novamente.");
      } finally {
        loginBusy = false;
        form.button.disabled = !configured;
        form.button.textContent = "Entrar";
      }
    });
    root.replaceChildren(form.wrapper);
  }

  function showVerification() {
    const loading = createLoadingScreen();
    if (protectedApp) {
      protectedApp.style.display = "none";
      protectedApp.inert = true;
      root.replaceChildren(protectedApp, loading);
    } else root.replaceChildren(loading);
  }

  async function verifyAccess() {
    if (!configured || disposed || logoutLocked) return;
    const attempt = ++version;
    showVerification();
    let timeout;
    let result;
    try {
      result = await Promise.race([
        getVerifiedAuthSession(),
        new Promise((resolve) => { timeout = setTimeout(() => resolve({ error: { code: "verification_unavailable" } }), 15000); }),
      ]);
    } catch {
      result = { error: { code: "verification_unavailable" } };
    } finally { clearTimeout(timeout); }
    if (attempt !== version) return;
    if (result.error) {
      const expired = ["session_expired", "session_invalid", "session_not_found", "refresh_token_not_found", "bad_jwt", "jwt_expired"].includes(result.error.code)
        || result.error.status === 401;
      showLogin(expired || (hadAccess && result.error.code === "session_missing")
        ? "Sua sessão expirou ou foi invalidada. Entre novamente."
        : result.error.code === "session_missing" ? "" : "Não foi possível validar sua sessão. Confira a conexão e entre novamente.");
      return;
    }
    if (result.user?.id !== adminAuthConfig.authorizedUid) {
      showLogin("Este usuário não tem autorização para acessar a administração.");
      return;
    }
    beginAdminSession();
    if (!protectedApp) {
      protectedApp = createProtectedApp({
        onLogout: async () => {
          const logoutVersion = ++version;
          logoutLocked = true;
          showLogin();
          try {
            const result = await signOutAuth();
            if (result.error && version === logoutVersion) showLogin("A tela foi bloqueada, mas não foi possível concluir a saída online. Tente novamente.");
          } catch {
            if (version === logoutVersion) showLogin("A tela foi bloqueada. Confira a conexão para concluir a saída online.");
          }
        },
      });
    }
    hadAccess = true;
    protectedApp.style.display = "";
    protectedApp.inert = false;
    root.replaceChildren(protectedApp);
    clearTimeout(expiryTimer);
    expiryTimer = setTimeout(() => {
      ++version;
      showLogin("Sua sessão expirou. Entre novamente.");
    }, Math.min(Math.max(0, result.session.expires_at * 1000 - Date.now()), 2147483647));
  }

  if (!configured) {
    showLogin("Acesso administrativo ainda não configurado. Valide o UID autorizado antes de ativar.");
    return root;
  }
  showVerification();
  enableAdminSessionProtection();
  const unsubscribeAuth = onAuthSessionChange((session) => {
    if (disposed || logoutLocked) return;
    ++version;
    if (!session) {
      showLogin(hadAccess ? "Sua sessão expirou ou foi encerrada. Entre novamente." : "");
      return;
    }
    // Avoid awaiting Auth methods inside Supabase's synchronous auth callback.
    showVerification();
    setTimeout(() => { void verifyAccess(); }, 0);
  });
  const revalidate = () => { if (!document.hidden) void verifyAccess(); };
  window.addEventListener("focus", revalidate);
  document.addEventListener("visibilitychange", revalidate);
  root.dispose = () => {
    if (disposed) return;
    disposed = true;
    ++version;
    unsubscribeAuth();
    window.removeEventListener("focus", revalidate);
    document.removeEventListener("visibilitychange", revalidate);
    removeProtectedApp();
    root.replaceChildren();
  };
  void verifyAccess();
  return root;
}
