# Login administrativo preparado, nao ativado

AdminAuthGate.js valida sessao com getSession e getUser no Supabase Auth e compara
o UID confirmado com adminAuthConfig.authorizedUid. Nao aceita senha local,
email como autorizacao, usuario_logado, parametro de URL ou UID do localStorage.

O novo gate nao esta importado em app.js. A configuracao permanece enabled:false
e o UID autorizado informado pelo administrador esta configurado como
2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e. O login atualmente publicado nao foi substituido.
AuthGate.js recebeu somente exports dos componentes visuais ja existentes.

## O que falta

1. Validar em homologacao o acesso real da conta jrmachado@sitio.com e confirmar
   que getUser retorna o UID configurado. A associacao email/UID foi informada
   pelo administrador, sem consulta ou alteracao de usuarios reais nesta etapa.
2. Validar login, senha incorreta, UID distinto, expiracao e renovacao com sessao
   real antes de autorizar a ativacao. A segunda conta deve permanecer intacta;
   ela nao recebe acesso administrativo apenas por ter uma sessao Supabase.
3. Autorizar ativacao e substituir apenas o gate administrativo em app.js,
   preservando a rota publica assinar-contrato antes desse gate.
4. Coordenar as politicas RLS por UID e a RPC em uma etapa separada autorizada.
   Gate de frontend sozinho nao protege um banco com grants/politicas publicas.

O app protegido e criado somente depois da verificacao remota do usuario.
Durante revalidacao sua interface fica oculta e inerte. Falhas, logout,
UID incorreto ou expiracao removem essa interface antes de apresentar login.
Cache local de clientes, reservas, financeiro e contratos nao e lido pelo gate
nem apagado. Nao ha limpeza automatica que possa perder historicos locais.
Os dados ainda presentes no armazenamento do navegador nao estao criptografados
e nao ficam protegidos contra acesso direto pelo dono desse dispositivo.

Eventos de Auth sao tratados fora do callback sincrono para evitar deadlock.
Versoes de validacao impedem respostas antigas de liberar acesso apos logout.
O fluxo publico de contratos e seus arquivos permanecem inalterados.

Antes de publicar, verificar tambem encerramento de tarefas de fundo/realtime
na saida administrativa; o layout legado nao oferece atualmente um dispose
completo. Essa preparacao bloqueia a visualizacao, sem modificar sincronizacao.
