# Salvamento transacional de reservas (preparacao local)

O arquivo SQL nao foi aplicado ao Supabase. Nao publicar o novo fluxo antes de
revisar o esquema/permissoes reais, validar a RPC num banco de homologacao e
autorizar sua instalacao. Nao existe fallback para a sincronizacao destrutiva.

## Contrato e limites

- A RPC usa SECURITY INVOKER, exige auth.uid() e concede execucao somente a
  authenticated. Tambem exige o UID administrativo validado
  2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e no banco, antes de qualquer gravacao.
  RLS e privilegios das tabelas existentes continuam valendo.
  Login local sem sessao Supabase nao pode gravar pela RPC.
- Nenhuma tabela, politica RLS ou usuario e criado pelo SQL. A assinatura publica
  e save_reservation_transaction(jsonb, jsonb). O segundo argumento e o estado
  original visto no formulario (null para criacao).
- Uma transacao grava a reserva e duas receitas apenas na criacao. IDs de
  receitas seguem o padrao deterministico existente. A nova reserva conserva
  um UUID durante todas as tentativas do mesmo formulario aberto.
- Na edicao, recebimentos confirmados e seus metadados nunca sao alterados.
  Cliente, sinal, forma e status de pagamento historicos nao podem ser mudados
  nesse fluxo. Essas alteracoes exigem uma operacao financeira separada.
- Alteracao de total pode ajustar exclusivamente o valor de uma unica receita
  pendente positiva ja existente, preservando ID e demais campos. Pendencias
  zeradas continuam intactas e nao tornam esse ajuste ambiguo. Mais de uma pendencia positiva,
  historico incompleto, saldo divergente ou total abaixo do recebido bloqueiam
  toda a operacao; nao ha reparacao automatica de dados antigos.
- Tentativas identicas usam o mesmo ID e retornam o estado confirmado sem
  recriar receitas. Edicoes concorrentes conflitantes sao recusadas.
- Locks SHARE ROW EXCLUSIVE nas duas tabelas serializam escritores e evitam
  concorrencia com fluxos legados durante a transacao. Leituras continuam
  permitidas. A duracao/custo deve ser avaliada em homologacao.
- Fluxos legados de exclusao/importacao continuam existentes e perigosos;
  esta mudanca nao os executa, remove ou corrige. O salvamento do formulario
  nao os chama direta ou indiretamente.

## Requisitos antes de qualquer instalacao

1. Confirmar tipos, defaults, constraints, triggers, grants e RLS das tabelas
   clients, reservations e finance_entries no ambiente alvo.
2. Verificar que IDs financeiros aceitam o formato textual ja usado pelo app.
3. Verificar permissoes de SELECT/INSERT/UPDATE e os locks para authenticated;
   a funcao nao amplia grants das tabelas nem ignora RLS.
4. Ter backup completo e restauracao comprovada em ambiente isolado.
5. Revisar testes com usuarios autenticados reais de homologacao, concorrencia,
   triggers e politicas reais. PostgreSQL em memoria confirma a logica SQL,
   mas nao comprova compatibilidade com o esquema de producao.
6. Autorizar separadamente a instalacao da RPC e a publicacao do frontend.

## Instalacao e reversao preparadas na Missao 06K

Os dois SQLs agora possuem transacao envolvendo preflight, criacao e permissoes.
Nenhum deles substitui funcoes existentes: qualquer nome/overload correspondente
interrompe a instalacao para revisao da definicao e ACL. Tipos/colunas, IDs,
privilegios e PKs basicos sao verificados sem consultar registros. Grants de
EXECUTE herdados sao removidos somente das tres funcoes novas; depois sao
concedidos os acessos especificos. A verificacao final aborta se restar acesso
fora da lista. Nenhuma permissao global/padrao ou de funcao antiga e modificada.

Para preparar as tres funcoes em uma unica transacao, use localmente:

```powershell
node sql/prepare_rpc_bundle.mjs
```

O comando apenas imprime o SQL combinado, sem conectar ao banco nem editar arquivos.
O resultado inclui hashes das definicoes e ACLs instaladas e proprietario para
registrar a baseline da reversao. NAO executar no banco sem autorizacao especifica.

rollback_prepared_rpcs.sql exige preencher hashes de definicoes/ACLs e proprietario registrados e
conferi-los antes de remover qualquer funcao. Remove somente as funcoes novas e
suas ACLs, sem CASCADE, tabelas, RLS ou registros. Antes de reverter, retirar seus
consumidores por meio de uma versao aprovada e compativel; nunca restaurar login
local ou acesso anonimo como atalho. Funcoes anteriores nao sao substituidas,
portanto nao ha definicoes antigas sobrescritas para restaurar.

O preflight nao substitui a auditoria dos triggers, CHECKs, defaults adicionais,
RLS real, dados historicos ou concorrencia/PostgREST. A consulta somente de
metadados da Missao 06J continua sendo necessaria. Os testes isolados confirmam
a logica no esquema simulado, nao equivalencia com producao.

## Compatibilidade com o diagnostico real - Missao 06M

O JSON real fornecido confirmou clients.id UUID e IDs/vinculos de reservas,
financeiro e contratos TEXT. Os preflights foram ajustados para esses tipos.
A busca do cliente converte somente o parametro de consulta para UUID, sem
modificar IDs armazenados. Valores NUMERIC(12,2), defaults, PKs, token UNIQUE,
grants e as 16 politicas permissivas foram reproduzidos e comparados isoladamente.

Consulte MISSION_06M_COMPATIBILITY.md para resultados e limites: testes em PG 17.5
versus producao PG 17.6, Auth simulado, backup e default ACLs ainda pendentes.
diagnose_rpc_install_permissions.sql prepara somente a consulta complementar
de metadados. Nenhum SQL foi executado no Supabase de producao.

Dados preenchidos ficam no formulario em falha. A confirmacao e emitida somente
apos resposta valida da RPC. Cache local so e atualizado depois desse retorno.
## Revisao da retomada em 2026-10-20

O diagnostico manual confirmou defaults de EXECUTE para anon, authenticated e
service_role. A normalizacao local das ACLs remove esses grants apenas dos novos
objetos, sem propagar grant options; reserva permite authenticated + UID no SQL,
enquanto leitura/assinatura permitem anon e authenticated por token. O owner
continua com os privilegios inerentes. RLS/grants de tabelas continuam pendentes.

Passaram 45 verificacoes SQL isoladas no esquema exportado, com PostgreSQL 17.5
(producao exportada: 17.6), testes de sessao/UI e uma regressao de logout: foco
e refresh nao podem reabrir o painel enquanto a saida remota estiver pendente.
Somente um novo login explicito pode liberar esse bloqueio. Flags seguem false.

O exportador PS1 e suas instrucoes foram preparados fora do Git. Nao houve dump
real nem ensaio de restauracao. A instalacao de utilitarios PG 17, exportacao
autorizada, inventario de Auth/Storage/cache e teste de recuperacao continuam
necessarios. Nao publicar o frontend dependente antes de instalar a RPC aprovada.

Se a resposta se perder depois do commit, repetir sem mudar os dados reutiliza
o identificador. Fechar/recarregar a pagina encerra esse rascunho; nao ha fila
persistente de tentativas nem credenciais administrativas no frontend.
