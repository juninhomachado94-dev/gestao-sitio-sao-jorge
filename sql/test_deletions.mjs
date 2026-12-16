// Run with Node 24 and @electric-sql/pglite 0.5.10. No network or persistent DB.
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { runInNewContext } from "node:vm";
import assert from "node:assert/strict";

const db = new PGlite();
const client = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
const free = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
const script = readFileSync(new URL("./delete_client_transaction.sql", import.meta.url), "utf8");
const admin = script.match(/auth.uid\(\) IS DISTINCT FROM '([^']+)'/)[1];
const rows = async (sql, params) => (await db.query(sql, params)).rows;
const state = () => rows(`select
  (select jsonb_agg(h order by entry_id) from finance_entry_history h) audit,
  (select jsonb_agg(c order by id) from clients c) clients,
  (select jsonb_agg(r order by id) from reservations r) reservations,
  (select jsonb_agg(f) from finance_entries f) finance,
  (select jsonb_agg(g) from generated_contracts g) contracts`);
const reserve = async (id, preview, local = false) => (await rows(
  "select manage_reservation_deletion($1,$2,$3,$4) result",
  [id, preview?.snapshot ?? null, Boolean(preview), local]))[0].result;
const customer = async (id, preview) => (await rows(
  "select delete_client_transaction($1,$2,$3) result",
  [id, preview?.snapshot ?? null, Boolean(preview)]))[0].result;

try {
  await db.exec(`
    create role authenticated; create role anon;
    create schema auth;
    create function auth.uid() returns uuid language sql as $$ select current_setting('test.uid')::uuid $$;
    set test.uid='${admin}';
    create table clients(id uuid primary key,name text);
    create table reservations(id text primary key,client_id text,client_name text,
      start_date date,end_date date,start_time time,end_time time,reservation_status text,
      deposit_value numeric(12,2) default 0,remaining_value numeric(12,2) default 100,
      total_value numeric(12,2) default 100,payment_status text default 'Pendente');
    create table finance_entries(id text primary key,client_id text,reservation_id text,client_name text,amount numeric);
    create table generated_contracts(id text primary key,client_id text,reservation_id text,
      client_name text,client_signature text,owner_signature text);
    create table finance_entry_history(entry_id text not null,before_entry jsonb,after_entry jsonb,request jsonb);
    alter table generated_contracts add column status text,add column signed_at timestamptz;
    grant all on clients,reservations,generated_contracts to anon,authenticated;
    alter table clients enable row level security;
    alter table reservations enable row level security;
    alter table generated_contracts enable row level security;
    create policy legacy on clients for all using(true);
    create policy legacy on reservations for all using(true);
    create policy legacy on generated_contracts for all using(true);
    insert into clients values ('${client}','A'),('${free}','B');
    insert into reservations(id,client_id,client_name,start_date,end_date,start_time,end_time,reservation_status)
      select id,upper('${client}'),'A',date '2030-01-01',date '2030-01-02','10:00','11:00','Confirmada'
      from unnest(array['clean','paid','signed','late','checkout','photo','local','deposit','both']) id;
    update reservations set deposit_value=10 where id='deposit';
    insert into finance_entries values ('f',null,'paid','A',10),('f2',null,'both','A',50);
    insert into generated_contracts values ('g',null,'signed','A','sig1','sig2'),('g2',null,'both','A','sig3','sig4');
  `);
  // Simulate a failure after privileges and policies have changed.
  await assert.rejects(db.exec(script.replace("COMMIT;", "SELECT 1/0; COMMIT;")), /division by zero/);
  await db.exec("rollback");
  const restored = await rows(`select has_table_privilege('anon','clients','DELETE') as old_acl,
    to_regprocedure('public.delete_client_transaction(uuid,text,boolean)') is null as no_rpc,
    not exists(select from pg_policy where polname='deny_direct_app_delete') as no_policy`);
  assert.deepEqual(restored,[{old_acl:true,no_rpc:true,no_policy:true}]);
  console.log("OK installation rollback restores privileges, policies and functions");
  await db.exec(script);
  const tables = ["clients","reservations","generated_contracts"];
  const direct = table => rows("delete from "+table+" returning id");
  const contract = id => rows("select delete_generated_contract($1)",[id]);
  const reset = () => rows("select clear_unprotected_data(true)");
  for (const role of ["anon","authenticated"]) {
    await db.exec("set role "+role+"; set test.uid='"+free+"'");
    for (const table of tables) {
      await assert.rejects(direct(table), /permission denied/);
      assert.equal((await rows("select has_table_privilege($1,'TRUNCATE') allowed",[table]))[0].allowed,false);
      assert.ok((await rows("select id from "+table)).length);
    }
    await assert.rejects(rows("select _deletion_inventory(null,'clean',null,false,false)"),/permission denied/);
    await assert.rejects(contract("g"),/permission denied|obrigat/);
    await assert.rejects(reset(),/permission denied|obrigat/);
    await assert.rejects(customer(free),/permission denied|autorizado/);
    await assert.rejects(reserve("clean"),/permission denied|autorizado/);
    await db.exec("reset role");
  }
  await db.exec("begin; grant delete on clients,reservations,generated_contracts to anon,authenticated");
  for (const role of ["anon","authenticated"]) {
    await db.exec("set role "+role+"; set test.uid='"+admin+"'");
    for (const table of tables) assert.deepEqual(await direct(table),[]);
    await db.exec("reset role");
  }
  await db.exec("rollback; set test.uid='"+admin+"'");
  console.log("OK direct DELETE/TRUNCATE denied, restrictive RLS after regrant, RPC roles");

  const preAudit = await state();
  const cleanPreview = await reserve("clean");
  await db.exec("begin");
  await db.query(`insert into finance_entry_history values
    ('removed',jsonb_build_object('client_id',$1::text,'reservation_id','clean'),null,'{}'),
    ('changed',null,'{"reservation_id":"late"}','{}'),
    ('request',null,null,'{"entry":{"reservation_id":"local"},"expected":{"reservation_id":"photo"}}')`,[free]);
  const audited = await state();
  await db.exec("set role authenticated");
  assert.equal((await customer(free)).can_delete,false);
  for (const id of ["clean","late","local","photo"]) assert.equal((await reserve(id)).action,"cancel");
  await reserve("clean",await reserve("clean"));
  await db.exec("reset role");
  assert.deepEqual((await state())[0].audit,audited[0].audit);
  await db.exec("rollback");
  assert.deepEqual(await state(),preAudit);
  await db.exec("begin; insert into finance_entry_history values ('new',null,'{\"reservation_id\":\"clean\"}','{}')");
  await assert.rejects(reserve("clean",cleanPreview),/alterado/);
  await db.exec("rollback");
  console.log("OK audit-only links, cancellation, stale preview and unchanged audit");

  await db.exec("set role authenticated");
  await assert.rejects(contract("g"),/assinado/);
  await assert.rejects(reset(),/financeiros/);
  await db.exec("reset role");
  await db.exec("begin; delete from finance_entries; delete from generated_contracts; delete from reservations");
  await db.exec(`insert into generated_contracts(id,client_signature) values('protected','signature');
    insert into finance_entry_history values('preserved',null,null,'{}')`);
  const protectedState = await state();
  await db.exec("savepoint guarded; set role authenticated");
  await assert.rejects(reset(),/assinado/);
  await db.exec("rollback to guarded; reset role");
  assert.deepEqual(await state(),protectedState);
  await db.exec("delete from generated_contracts; insert into generated_contracts(id) values('draft'),('draft2'); set role authenticated");
  await contract("draft");
  assert.deepEqual(await rows("select id from generated_contracts"),[{id:"draft2"}]);
  await reset();
  await db.exec("reset role");
  assert.deepEqual((await state())[0].audit,protectedState[0].audit);
  for (const table of tables) assert.deepEqual(await rows("select id from "+table),[]);
  await db.exec("rollback");
  assert.deepEqual(await state(),preAudit);
  console.log("OK authenticated contract deletion, protected reset, atomic rollback");
  await db.exec("set role anon");
  await assert.rejects(reserve("clean"), /permission denied/);
  await db.exec("reset role; set role authenticated; set test.uid='"+free+"'");
  await assert.rejects(customer(free), /autorizado/);
  await db.exec("set test.uid='"+admin+"'");
  const linked = await customer(client);
  assert.equal(linked.can_delete, false);
  await assert.rejects(customer(client, linked), /preservado/);
  assert.equal((await customer(free)).can_delete, true);
  assert.equal((await reserve("clean")).action, "delete");
  for (const id of ["paid","signed","both","deposit"]) assert.equal((await reserve(id)).action, "cancel");
  await db.exec("reset role");
  const before = await state();
  await db.exec("begin");
  await customer(free, await customer(free));
  await reserve("clean", await reserve("clean"));
  await reserve("both", await reserve("both"));
  assert.notDeepEqual(await state(), before);
  await assert.rejects(db.exec("select 1/0"), /division by zero/);
  await db.exec("rollback");
  assert.deepEqual(await state(), before);
  console.log("OK authorization, dependencies, rollback of both deletes and cancellation");

  const freePreview = await customer(free);
  await db.exec("begin");
  await db.query("insert into finance_entries values ('direct',$1,null,'B',0)",[free]);
  assert.equal((await customer(free)).can_delete,false);
  await assert.rejects(customer(free,freePreview),/preservado/);
  await db.exec("rollback");
  await db.exec("begin");
  await db.query("update clients set name='Changed' where id=$1",[free]);
  await assert.rejects(customer(free,freePreview),/preservado/);
  await db.exec("rollback");
  const stale = await reserve("late");
  await db.exec("insert into finance_entries values ('late',null,'late','A',0)");
  await assert.rejects(reserve("late", stale), /alterado/);
  assert.equal((await reserve("late")).action,"cancel");
  await db.exec(`create table checkout_checklists(client_id uuid,reservation_id text);
    insert into checkout_checklists values(null,'checkout');
    create schema storage; create table storage.objects(bucket_id text,name text);
    insert into storage.objects values('checkout-photos','photo/path/file');`);
  for (const id of ["checkout","photo"]) assert.equal((await reserve(id)).action,"cancel");
  console.log("OK stale confirmation, zero payment, optional checkout and storage");

  await db.exec(`
    alter table reservations add column event_type text,add column payment_method text,add column notes text;
    alter table finance_entries add column type text,add column origin text,add column description text,
      add column status text,add column payment_method text,add column payment_date date,add column notes text;
    grant usage on schema auth to authenticated;
    grant select,insert,update on finance_entries to authenticated;
  `);
  await db.exec(readFileSync(new URL("./save_reservation_transaction.sql",import.meta.url),"utf8"));
  await db.exec(readFileSync(new URL("./operational_archive.sql",import.meta.url),"utf8"));
  const remove = async (kind,id,preview,local=false) => (await rows(
    "select remove_operational_record($1,$2,$3,$4) result",[kind,id,local,preview?.snapshot ?? null]))[0].result;
  await db.exec("set role anon");
  await assert.rejects(remove("client",free),/permission denied/);
  await db.exec("reset role; set role authenticated; set test.uid='"+free+"'");
  await assert.rejects(remove("reservation","both"),/obrigatório/);
  await db.exec("set test.uid='"+admin+"'");
  await assert.rejects(db.exec("update clients set archived_at=now()"),/autorização/);
  const person = "cccccccc-cccc-cccc-cccc-cccccccccccc";
  await db.query("insert into clients(id,name) values($1,'Fictício')",[person]);
  const booking = {client_id:person,client_name:"Fictício",start_date:"2032-06-01",end_date:"2032-06-02",
    start_time:"09:00",end_time:"17:00",event_type:"Teste",total_value:100,deposit_value:25,
    remaining_value:75,payment_method:"Pix",payment_status:"Sinal pago",reservation_status:"Confirmada",notes:""};
  const create = id => rows("select save_reservation_transaction($1::jsonb,null)",[JSON.stringify({...booking,id})]);
  await create("first");
  await assert.rejects(create("second"),/reserva ativa/);
  const pendingArchive = await remove("reservation","first");
  assert.equal(pendingArchive.action,"archive");
  await remove("reservation","first",pendingArchive);
  await create("second");
  await assert.rejects(db.exec("update reservations set reservation_status='Confirmada' where id='first'"),/arquivado/);
  const personPreview = await remove("client",person);
  assert.deepEqual(personPreview.reservation_ids,["second"]);
  await db.exec("reset role");
  const unchanged = await state();
  await db.exec("begin");
  await remove("client",person,personPreview);
  const afterArchive = (await state())[0];
  assert.ok(afterArchive.clients.find(c=>c.id===person).archived_at);
  assert.ok(afterArchive.reservations.filter(r=>r.client_id===person).every(r=>r.archived_at && r.reservation_status==="Cancelada"));
  assert.deepEqual(afterArchive.finance,unchanged[0].finance);
  assert.deepEqual(afterArchive.contracts,unchanged[0].contracts);
  await assert.rejects(create("third"),/cliente ativo/);
  await db.exec("rollback");
  assert.deepEqual(await state(),unchanged);
  await db.exec("begin");
  const staleClient = await remove("client",person);
  await db.exec("update reservations set notes='outra edição' where id='second'");
  await assert.rejects(remove("client",person,staleClient),/alterados/);
  await db.exec("rollback");
  console.log("OK creation, date reuse, client archive, stale confirmation, rollback, archive guards");
  const cache = new Map([["clientes",JSON.stringify([{id:client},{id:free}])],
    ["reservas",JSON.stringify(before[0].reservations.map(r => ({id:r.id,clientId:r.client_id,dataEntrada:r.start_date,reservationStatus:r.reservation_status})))],
    ["sitio-sao-jorge-checkout-occurrences",'[{"reservationId":"local"}]']]);
  globalThis.window = { localStorage: { getItem:key=>cache.get(key), setItem:(k,v)=>cache.set(k,v) } };
  globalThis.fakeDb = {
    auth: {getSession:async()=>({data:{session:{}}})},
    rpc:async (name,args) => {
      assert.equal(name,"remove_operational_record");
      return {data:await remove(args.p_kind,args.p_id,{snapshot:args.p_expected_snapshot},args.p_local_history)};
    }
  };
  registerHooks({resolve(specifier, context, next) {
    if (specifier === "./supabaseClient.js") return {shortCircuit:true,url:"data:text/javascript,export const supabase=globalThis.fakeDb"};
    return next(specifier,context);
  }});
  const api = await import("../src/services/dataService.js");
  const initial = await state();
  for (const id of ["clean","both","local"]) {
    const {preview,error} = await api.inspectReservationDeletion(id);
    assert.ok(preview,error?.message);
    assert.equal(preview.action,id==="clean"?"delete":"archive");
    const result = await api.confirmReservationDeletion(id,preview);
    assert.ok(result.ok,result.error?.message);
  }
  const inspection = await api.inspectClientDeletion(free);
  assert.ok(inspection.ok,inspection.error?.message);
  const result = await api.deleteClient(free,inspection.preview);
  assert.ok(result.ok,result.error?.message);
  const expected = structuredClone(initial);
  expected[0].clients = expected[0].clients.filter(c=>c.id!==free);
  expected[0].reservations = expected[0].reservations.filter(r=>r.id!=="clean");
  for (const row of expected[0].reservations) if (["both","local"].includes(row.id)) {
    row.reservation_status="Cancelada";
    row.archived_at=(await state())[0].reservations.find(item=>item.id===row.id).archived_at;
    assert.ok(row.archived_at);
  }
  assert.deepEqual(await state(),expected);
  assert.deepEqual(JSON.parse(cache.get("clientes")),[{id:client}]);
  assert.deepEqual(JSON.parse(cache.get("reservas")),expected[0].reservations.filter(r=>r.client_id!==person).map(r=>({id:r.id,clientId:r.client_id,dataEntrada:r.start_date,reservationStatus:r.reservation_status,...(r.archived_at?{archivedAt:r.archived_at}:{})})));
  console.log("OK service, cache, individual deletes, local history, payments and signatures");
  // Exercise the same cached views used by the calendar, reminders and reports.
  const ledgerKey = "sitio-sao-jorge-finance";
  const ledger = {
    revenues: [
      {id:"settled",reservationId:"both",status:"recebido",value:50},
      {id:"unpaid",reservationId:"both",status:"pendente",value:90},
      {id:"active",reservationId:"paid",clientId:client,status:"pendente",value:10},
    ],
    fixedExpenses: [],
    variableExpenses: [{id:"cost",reservationId:"both",status:"pago",value:15}],
  };
  cache.set(ledgerKey,JSON.stringify(ledger));
  // Supply no response to background refresh. No network or live SDK.
  fakeDb.from = () => ({select:()=>({order:async()=>({data:null})})});
  const {filterFinanceForPrimaryViews} = await import("../src/services/recordIntegrityService.js");
  const operational = () => filterFinanceForPrimaryViews(api.getFinance(),api.getClients(),api.getReservations());
  assert.deepEqual(api.getReservations("archived").map(r=>r.id),["both","local"]);
  assert.ok(!api.getReservations().some(r=>["clean","both","local"].includes(r.id)));
  assert.deepEqual(operational().revenues.map(r=>r.value),[50,10]);
  assert.equal(operational().variableExpenses[0].value,15);
  assert.deepEqual(api.getFinance({includeArchived:true}),ledger);
  const originalCache = new Map(cache);
  await db.exec("begin");
  const clientReview = await api.inspectClientDeletion(client);
  assert.equal(clientReview.preview.action,"archive");
  const archivedClient = await api.deleteClient(client,clientReview.preview);
  assert.ok(archivedClient.ok,archivedClient.error?.message);
  assert.equal(api.getClients().length,0);
  assert.equal(api.getClients("archived")[0].id,client);
  assert.equal(api.getReservations().length,0);
  assert.deepEqual(operational().revenues.map(r=>r.value),[50]);
  assert.deepEqual(JSON.parse(cache.get(ledgerKey)),ledger);
  const preservedState = (await state())[0];
  for (const key of ["finance","contracts","audit"]) assert.deepEqual(preservedState[key],initial[0][key]);
  assert.ok(preservedState.reservations.filter(r=>r.client_id.toLowerCase()===client).every(r=>r.archived_at && r.reservation_status==="Cancelada"));
  assert.ok(preservedState.reservations.some(r=>r.id==="second" && !r.archived_at));
  await db.exec("rollback");
  cache.clear();
  for (const [key,value] of originalCache) cache.set(key,value);
  cache.delete(ledgerKey);
  console.log("OK operational views, archived search, pending charges excluded, receipts and expenses retained");
  const key = "sitio-sao-jorge-generated-contracts";
  cache.set(key,JSON.stringify([{id:"draft"},{id:"g"}]));
  const cached = new Map(cache);
  const rpc = fakeDb.rpc;
  fakeDb.rpc = async (name, args) => {
    if (name === "delete_generated_contract") return {data:(await contract(args.p_contract_id))[0].delete_generated_contract};
    if (name === "clear_unprotected_data") return {data:(await reset())[0].clear_unprotected_data};
    throw new Error("Unexpected RPC");
  };
  await db.exec("insert into generated_contracts(id) values('draft'); set role authenticated");
  await assert.rejects(api.deleteContract("g"),/assinado/);
  assert.deepEqual(cache,cached);
  await api.deleteContract("draft");
  assert.deepEqual(JSON.parse(cache.get(key)),[{id:"g"}]);
  cache.delete("sitio-sao-jorge-checkout-occurrences");
  const preserved = new Map(cache);
  await assert.rejects(api.clearAllData(),/financeiros/);
  assert.deepEqual(cache,preserved);
  await db.exec("reset role");
  fakeDb.rpc = rpc;
  console.log("OK contract and reset services preserve cache on rejection");
  // Exercise the actual page callbacks without loading DOM, SDK or app startup.
  for (const kind of ["Client","Reservation"]) {
    const source = readFileSync(new URL("../src/js/pages/"+kind+"sPage.js", import.meta.url),"utf8");
    const handler = source.match(new RegExp("  async function delete"+kind+"[^]*?\\n  }"))[0];
    let calls = 0;
    let renders = 0;
    let accept = false;
    let success = false;
    let action = "delete";
    const alerts = [];
    const prompts = [];
    const inspect = async () => ({ok:true,preview:{action,reservation_ids:[]}});
    const confirm = async () => { calls++; return {ok:success,error:new Error("recusada")}; };
    const render = () => { renders++; };
    const scope = {
      window:{alert:msg=>alerts.push(msg),confirm:msg=>{prompts.push(msg); return accept;}},
      clients:[{id:"x",name:"Fictício"}],reservations:[{id:"x"}],saveFeedback:{},
      deletingClient:false,deletingReservation:false,isSaving:false,
      inspectClientDeletion:inspect,inspectReservationDeletion:inspect,
      deleteStoredClient:confirm,confirmReservationDeletion:confirm,
      renderClients:render,renderReservations:render,getStoredReservations:()=>[],
    };
    const click = runInNewContext("("+handler+")",scope);
    await click("x");
    assert.equal(calls,0);
    accept = true;
    await Promise.all([click("x"),click("x")]);
    assert.deepEqual(alerts,["recusada"]);
    assert.equal(calls,1);
    assert.equal(renders,0);
    success = true;
    await click("x");
    assert.equal(renders,1);
    assert.match(prompts.at(-1),/Excluir definitivamente/);
    if (kind==="Reservation") {
      action="archive";
      await click("x");
      assert.match(prompts.at(-1),/liberar as datas/);
      assert.match(scope.saveFeedback.textContent,/arquivada/);
    }
  }
  console.log("OK page callbacks, dismissal, double click, refusal, delete and archive prompts");
} catch (e) {
  console.error(e.query,e.message,e.where,e.position,e.stack?.slice(0,500));
  process.exitCode=1;
} finally {
  await db.close();
}
