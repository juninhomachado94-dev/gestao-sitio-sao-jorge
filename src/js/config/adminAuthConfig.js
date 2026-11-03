// UID informado pelo administrador. A ativacao aguarda validacao do acesso real.
// O UID nao e um segredo. A autorizacao definitiva dos dados depende de RLS.
export const adminAuthConfig = Object.freeze({
  enabled: false,
  authorizedUid: "2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e",
});
