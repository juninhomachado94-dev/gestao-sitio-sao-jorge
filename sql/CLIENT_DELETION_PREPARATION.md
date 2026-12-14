# Exclusão individual de clientes e reservas

Preparação local. O arquivo `delete_client_transaction.sql` reúne quatro RPCs e
a função interna `_deletion_inventory` em uma transação. Nenhuma instalação
persistente foi feita. O script recusa substituição de funções existentes.

## Comportamento

- `delete_client_transaction(uuid,text,boolean)` bloqueia clientes com reservas
  de qualquer status, inclusive canceladas, e clientes com histórico vinculado.
  Só pode remover o cliente solicitado.
- `manage_reservation_deletion(text,text,boolean,boolean)` exclui uma reserva
  livre. Com histórico, só atualiza `reservation_status` para `Cancelada`.
  Lançamentos de qualquer valor, contratos assinados ou não, evidência de
  pagamento na reserva, checkout e fotos impedem a remoção. O último argumento
  permite que evidência local limite a ação ao cancelamento.
- As duas operações exigem sessão administrativa e confirmação da prévia.
  A RPC recalcula os vínculos sob bloqueio e recusa uma confirmação desatualizada.
  A interface só muda o cache do alvo após conferir a resposta. Não há exclusão
  por diferença de listas. Uma falha de rede após o envio exige conferir o estado
  online antes de repetir.
- Os tipos seguem `MISSION_06M_COMPATIBILITY.md`. O cliente usa UUID e os
  vínculos e IDs das reservas usam texto. As tabelas de checkout e
  `storage.objects` são consultadas quando existem. Falhas de acesso ou de
  leitura interrompem a operação. Dados locais de outro navegador ficam fora
  do alcance da RPC. Registros ambíguos sem reserva vinculada podem impedir
  exclusão por coincidência do cliente ou nome sem ID confiável.

## Proteção da auditoria e das exclusões diretas

O inventário exige public.finance_entry_history. Sob bloqueio, confere
before_entry, after_entry e request (entry e expected) por lançamento.
Nenhuma rotina altera a auditoria.

O script revoga DELETE e TRUNCATE de PUBLIC, anon e authenticated nas tabelas
clients, reservations e generated_contracts. Adiciona políticas restritivas só
para DELETE dos papéis de aplicação, mantendo leitura, inclusão e edição.
A função interna fica sem execução pelos papéis da API. As quatro RPCs exigem
o UID administrativo e sessão Supabase válida.

- delete_generated_contract(text) remove apenas um contrato sem assinatura do cliente.
- clear_unprotected_data(boolean) atende à limpeza explícita em Configurações.
  Com lançamentos financeiros, vínculos protegidos ou contratos assinados,
  a transação inteira é revertida. A interface também verifica histórico local.
  A limpeza pode levar mais tempo por conferir cada registro individualmente.

## Verificação isolada

Com Node 24 e `@electric-sql/pglite@0.5.10` disponível, execute
`node sql/test_deletions.mjs`. O teste cria um banco descartável em memória
com as colunas usadas, autenticação simulada e registros fictícios. Exercita
as RPCs, o serviço e as funções dos botões com diálogos simulados. Compara o
estado inteiro das cinco tabelas após erro forçado e rollback. Não usa a rede.

## Antes da publicação

Validar em homologação os metadados atuais, o UID administrativo, o proprietário
com BYPASSRLS, as permissões de bloqueio, os vínculos opcionais, o caminho das
fotos e possíveis rotinas anteriores. Conferir autenticação, PostgREST,
concorrência e navegador.

Após autorização e backup verificado, aplicar o arquivo SQL antes da interface
e confirmar que das novas funções, só as quatro RPCs estão acessíveis ao papel authenticated.
Registrar proprietário, definições e permissões para uma eventual reversão.
Em caso de falha na transação, o PostgreSQL desfaz as alterações. Após commit,
reverter o código ou remover funções não recupera linhas. Para recuperação de
dados, validar o backup em isolamento e restaurar somente os registros afetados.
