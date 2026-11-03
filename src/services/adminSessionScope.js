// Inactive until the prepared AdminAuthGate is explicitly used.
let enforced = false;
let active = false;
let generation = 0;
const pending = new Set();
const cleanups = new Set();

export function enableAdminSessionProtection() {
  enforced = true;
}

export function beginAdminSession() {
  active = true;
}

export function canAccessAdminData() {
  return !enforced || active;
}

export function captureAdminSession() {
  const current = generation;
  return () => canAccessAdminData() && current === generation;
}

export function registerAdminCleanup(cleanup) {
  cleanups.add(cleanup);
  return () => cleanups.delete(cleanup);
}

export function endAdminSession() {
  if (!enforced) return;
  active = false;
  generation += 1;
  for (const controller of pending) controller.abort();
  pending.clear();
  for (const cleanup of [...cleanups]) {
    try { cleanup(); } catch { /* All remaining resources must still be closed. */ }
  }
  cleanups.clear();
}

export async function adminScopedFetch(input, options = {}) {
  const url = new URL(typeof input === "string" ? input : input.url);
  if (!enforced || url.pathname.startsWith("/auth/v1/")) return fetch(input, options);
  if (!canAccessAdminData()) throw new Error("Sessao administrativa encerrada.");
  const current = captureAdminSession();
  const controller = new AbortController();
  const upstreamSignal = options.signal ?? (typeof input === "object" ? input.signal : null);
  const abort = () => controller.abort();
  if (upstreamSignal?.aborted) abort();
  upstreamSignal?.addEventListener("abort", abort, { once: true });
  pending.add(controller);
  try {
    const response = await fetch(input, { ...options, signal: controller.signal });
    // Consume the response before releasing cancellation protection.
    const body = await response.arrayBuffer();
    if (!current()) throw new Error("Resposta de uma sessao encerrada descartada.");
    return new Response([204, 205, 304].includes(response.status) ? null : body,
      { status: response.status, statusText: response.statusText, headers: response.headers });
  } finally {
    pending.delete(controller);
    upstreamSignal?.removeEventListener("abort", abort);
  }
}
