const CLIENTS_STORAGE_KEY = "clientes";
const RESERVATIONS_STORAGE_KEY = "reservas";
import { canAccessAdminData, captureAdminSession } from "./adminSessionScope.js";
const FINANCE_STORAGE_KEY = "sitio-sao-jorge-finance";
const CONTRACTS_STORAGE_KEY = "sitio-sao-jorge-generated-contracts";
const SETTINGS_STORAGE_KEY = "sitio-sao-jorge-settings";
const OWNER_SIGNATURE_STORAGE_KEY = "assinatura_proprietario";
const useOnlineDatabase = true;

const emptyFinance = {
  revenues: [],
  fixedExpenses: [],
  variableExpenses: [],
};
const demoRecordTerms = [
  "mariana alves",
  "carlos mendes",
  "ana paula",
  "cliente teste",
  "reserva teste",
];
let hasLoadedFinanceFromSupabase = false;
let hasLoadedClientsFromSupabase = false;
let hasLoadedReservationsFromSupabase = false;
let hasLoadedContractsFromSupabase = false;
let clientsMutationVersion = 0;
let reservationsMutationVersion = 0;
let financeMutationVersion = 0;
let contractsMutationVersion = 0;
let realtimeChannel = null;

export function getClients() {
  if (useOnlineDatabase) {
    return getOnlineClients();
  }

  return sanitizeList(readList(CLIENTS_STORAGE_KEY), "clientes");
}

export function saveClients(data) {
  if (useOnlineDatabase) {
    saveOnlineClients(data);
    return;
  }

  writeValue(CLIENTS_STORAGE_KEY, sanitizeList(data, "clientes"));
}

export async function inspectClientDeletion(clientId) {
  return requestClientDeletion(clientId);
}

export async function deleteClient(clientId, confirmation) {
  if (confirmation?.client_id !== clientId || confirmation?.can_delete !== true
    || !/^[a-f0-9]{32}$/.test(confirmation?.snapshot || "")
    || !Array.isArray(confirmation?.reservation_ids)
    || confirmation.reservation_ids.some((id) => typeof id !== "string")
    || new Set(confirmation.reservation_ids).size !== confirmation.reservation_ids.length) {
    return { ok: false, error: new Error("Confira os vínculos e confirme a exclusão antes de continuar.") };
  }
  return requestClientDeletion(clientId, confirmation);
}

async function requestClientDeletion(clientId, confirmation = null) {
  const currentSession = captureAdminSession();
  if (!clientId || !useOnlineDatabase || !currentSession()) {
    return { ok: false, error: new Error("A exclusão exige uma sessão online válida.") };
  }
  try {
    const supabase = await getSupabaseClient();
    const session = await supabase.auth.getSession();
    if (session.error || !session.data?.session || !currentSession()) {
      return { ok: false, error: new Error("Entre com sua sessão administrativa online para conferir os vínculos.") };
    }
    const { data, error } = await supabase.rpc("delete_client_transaction", {
      p_client_id: clientId,
      p_expected_snapshot: confirmation?.snapshot ?? null,
      p_confirm: Boolean(confirmation),
    });
    if (!currentSession()) throw new Error("Sessão encerrada. Confira o estado online antes de repetir.");
    if (error) {
      return { ok: false, error: ["PGRST202", "42883"].includes(error.code)
        ? new Error("Exclusão segura ainda não instalada. Nenhum sucesso foi confirmado.") : error };
    }
    if (data?.ok !== true || data.client_id !== clientId
      || !Array.isArray(data.reservation_ids)
      || data.reservation_ids.some((id) => typeof id !== "string")
      || new Set(data.reservation_ids).size !== data.reservation_ids.length) {
      throw new Error("Resposta do servidor não confirmada. Atualize os dados antes de repetir.");
    }
    if (!confirmation) {
      const counts = ["total", "future", "ongoing", "past", "confirmed", "cancelled", "preReserved", "reserved", "invalid"];
      const links = ["finance", "contracts", "checklists", "occurrences", "photos", "unresolvedHistory"];
      if (data.deleted !== false || !/^[a-f0-9]{32}$/.test(data.snapshot || "")
        || typeof data.can_delete !== "boolean"
        || counts.some((key) => !Number.isSafeInteger(data.summary?.[key]) || data.summary[key] < 0)
        || links.some((key) => !Number.isSafeInteger(data.dependencies?.[key]) || data.dependencies[key] < 0)
        || data.summary.total !== data.reservation_ids.length
        || (data.can_delete && (data.summary.invalid !== 0 || links.some((key) => data.dependencies[key] !== 0)))) {
        throw new Error("Inventário incompleto. Exclusão bloqueada para preservar o histórico.");
      }
      return { ok: true, preview: data };
    }
    const expectedIds = new Set(confirmation.reservation_ids);
    if (data.deleted !== true || data.snapshot !== confirmation.snapshot
      || data.reservation_ids.length !== expectedIds.size
      || data.reservation_ids.some((id) => !expectedIds.has(id))) {
      throw new Error("Exclusão não confirmada. Confira os registros online antes de repetir.");
    }
    // Only acknowledged IDs leave the local view; no list-difference synchronization.
    try {
      const readCache = (key) => {
        const value = JSON.parse(window.localStorage.getItem(key) ?? "[]");
        if (!Array.isArray(value)) throw new Error("Cache inválido; não sobrescrever.");
        return value;
      };
      const nextReservations = readCache(RESERVATIONS_STORAGE_KEY).filter((item) => !expectedIds.has(item?.id));
      const nextClients = readCache(CLIENTS_STORAGE_KEY).filter((item) => item?.id !== clientId);
      clientsMutationVersion += 1;
      reservationsMutationVersion += 1;
      writeValue(RESERVATIONS_STORAGE_KEY, nextReservations);
      writeValue(CLIENTS_STORAGE_KEY, nextClients);
    } catch {
      return { ok: false, serverConfirmed: true, error: new Error("Exclusão confirmada no servidor, mas o cache local não foi atualizado. Confira os dados online antes de repetir; não limpe o armazenamento.") };
    }
    return { ok: true, clientId, reservationIds: data.reservation_ids };
  } catch (error) {
    return { ok: false, error: new Error(error?.message || "Não foi possível confirmar a exclusão. Confira a conexão antes de repetir.") };
  }
}


export async function inspectReservationDeletion(reservationId) {
  return requestReservationDeletion(reservationId);
}

export async function confirmReservationDeletion(reservationId, preview) {
  if (!preview || preview.reservation_id !== reservationId ||
    !/^[a-f0-9]{32}$/.test(preview.snapshot || "") ||
    !["delete", "cancel"].includes(preview.action)) {
    return { ok: false, error: new Error("Confirmação de exclusão inválida.") };
  }
  return requestReservationDeletion(reservationId, preview);
}

async function requestReservationDeletion(reservationId, preview = null) {
  const sessionActive = captureAdminSession();
  if (!reservationId || !useOnlineDatabase || !sessionActive()) {
    return { ok: false, error: new Error("É necessária uma sessão online válida.") };
  }
  try {
    const supabase = await getSupabaseClient();
    const { data: auth, error: authError } = await supabase.auth.getSession();
    if (authError || !auth?.session || !sessionActive()) {
      throw new Error("Entre com sua sessão administrativa online.");
    }
    const { data, error } = await supabase.rpc("manage_reservation_deletion", {
      p_reservation_id: reservationId,
      p_expected_snapshot: preview?.snapshot ?? null,
      p_confirm: Boolean(preview),
    });
    if (!sessionActive()) throw new Error("Sessão encerrada; verifique o estado online.");
    if (error) throw new Error(["PGRST202","42883"].includes(error.code)
      ? "Exclusão segura de reservas ainda não instalada." : error.message);
    if (data?.ok !== true || data.reservation_id !== reservationId) {
      throw new Error("Resposta inesperada do servidor; confira os dados online.");
    }
    if (!preview) {
      const keys = ["finance","contracts","photos","unresolvedHistory"];
      if (data.confirmed !== false || !/^[a-f0-9]{32}$/.test(data.snapshot || "") ||
        !["delete","cancel"].includes(data.action) ||
        keys.some(key => !Number.isSafeInteger(data.dependencies?.[key]) || data.dependencies[key] < 0) ||
        (data.action === "delete" && keys.some(key => data.dependencies[key] !== 0))) {
        throw new Error("Inventário incompleto; não foi possível liberar exclusão.");
      }
      return { ok: true, preview: data };
    }
    if (data.confirmed !== true || data.action !== preview.action ||
      data.snapshot !== preview.snapshot) {
      throw new Error("Operação não confirmada; confira o banco antes de repetir.");
    }
    try {
      const cache = JSON.parse(window.localStorage.getItem(RESERVATIONS_STORAGE_KEY) ?? "[]");
      if (!Array.isArray(cache)) throw new Error("Cache inválido.");
      const updated = data.action === "delete"
        ? cache.filter(row => row?.id !== reservationId)
        : cache.map(row => row?.id === reservationId ? { ...row, reservationStatus: "Cancelada" } : row);
      reservationsMutationVersion += 1;
      writeValue(RESERVATIONS_STORAGE_KEY, updated);
    } catch {
      return { ok: false, serverConfirmed: true, action: data.action,
        error: new Error("Operação confirmada no banco; atualize a visualização. Não repita a operação.") };
    }
    return { ok: true, action: data.action, reservationId };
  } catch (error) {
    return { ok: false, error: new Error(error?.message || "Falha de conexão; confira online antes de repetir.") };
  }
}

export function getReservations() {
  if (useOnlineDatabase) {
    return getOnlineReservations();
  }

  return sanitizeList(readList(RESERVATIONS_STORAGE_KEY), "reservas");
}

export function saveReservations(_data) {
  // Nunca sincronizar exclusões por diferença entre listas locais e dados reais.
  throw new Error("Sincronização de reservas por listas desativada. Utilize operações individuais no servidor.");
}

export async function saveReservationTransaction(reservation, expectedReservation = null) {
  const currentSession = captureAdminSession();
  if (!reservation?.id || !useOnlineDatabase) {
    return { ok: false, error: new Error("A gravação confirmada exige conexão com o banco online.") };
  }
  try {
    const supabase = await getSupabaseClient();
    const session = await supabase.auth.getSession();
    if (!currentSession()) return { ok: false, error: new Error("Sessao encerrada antes da gravacao.") };
    if (session.error || !session.data?.session) {
      return { ok: false, error: new Error("Entre com uma sessão online válida para salvar a reserva.") };
    }
    const { data, error } = await supabase.rpc("save_reservation_transaction", {
      p_reservation: mapReservationToSupabase(reservation),
      p_expected_reservation: expectedReservation ? mapReservationToSupabase(expectedReservation) : null,
    });
    if (!currentSession()) return { ok: false, error: new Error("Sessao encerrada. Confira a reserva online ao entrar novamente antes de repetir.") };
    if (error) {
      return { ok: false, error: ["PGRST202", "42883"].includes(error.code)
        ? new Error("Salvamento transacional ainda não configurado. Nenhuma confirmação foi emitida.") : error };
    }
    if (data?.ok !== true || String(data.reservation?.id) !== String(reservation.id)
      || !Array.isArray(data.finance_entries)
      || data.finance_entries.some((entry) => String(entry.reservation_id) !== String(reservation.id))) {
      return { ok: false, error: new Error("Resposta de gravação não confirmada. Tente novamente com os mesmos dados.") };
    }
    const savedReservation = mapReservationFromSupabase(data.reservation);
    const storedReservations = readList(RESERVATIONS_STORAGE_KEY);
    reservationsMutationVersion += 1;
    writeValue(RESERVATIONS_STORAGE_KEY, [savedReservation, ...storedReservations.filter((item) => item.id !== savedReservation.id)]);
    const storedFinance = normalizeFinance(readValue(FINANCE_STORAGE_KEY, emptyFinance));
    const linkedFinance = mapFinanceFromSupabase(data.finance_entries);
    const mergedFinance = Object.fromEntries(Object.keys(emptyFinance).map((key) => [key, [
      ...storedFinance[key].filter((entry) => (entry.reservationId ?? entry.reservation_id) !== savedReservation.id),
      ...linkedFinance[key],
    ]]));
    financeMutationVersion += 1;
    writeValue(FINANCE_STORAGE_KEY, mergedFinance);
    return { ok: true, reservation: savedReservation, error: null };
  } catch {
    return { ok: false, error: new Error("Não foi possível confirmar a gravação. Confira a conexão e tente novamente com os mesmos dados.") };
  }
}

export function getFinance() {
  if (useOnlineDatabase) {
    return getOnlineFinance();
  }

  const finance = sanitizeFinance(readValue(FINANCE_STORAGE_KEY, emptyFinance));

  return {
    revenues: Array.isArray(finance.revenues) ? finance.revenues : [],
    fixedExpenses: Array.isArray(finance.fixedExpenses) ? finance.fixedExpenses : [],
    variableExpenses: Array.isArray(finance.variableExpenses) ? finance.variableExpenses : [],
  };
}

export function saveFinance() {
  throw new Error("Gravação financeira por lista bloqueada. Utilize uma operação individual confirmada.");
}

export async function mutateFinanceEntry(action, section, item, expected, operationId) {
  const currentSession = captureAdminSession();
  const type = { revenues: "receita", fixedExpenses: "gasto_fixo", variableExpenses: "gasto_variavel" }[section];
  if (!type || !item?.id || !operationId || !["create", "update", "delete"].includes(action)) {
    return { ok: false, error: new Error("Operação financeira inválida.") };
  }
  const baseline = expected?.serverSnapshot;
  if (action !== "create" && (!baseline || baseline.id !== item.id)) {
    return { ok: false, error: new Error("Recarregue os dados online antes de alterar este lançamento.") };
  }
  let entry = { id: item.id };
  if (action !== "delete") {
    entry = baseline ? { ...baseline } : mapFinanceEntryToSupabase(item, type);
    entry.description = item.description;
    entry.amount = Number(item.value ?? item.amount);
    entry.status = item.status;
    if (section === "revenues") {
      entry.payment_date = item.date || null;
      entry.payment_method = item.paymentMethod;
      if (!baseline || item.reference !== expected.reference) entry.client_name = item.reference || "";
    } else {
      entry.category = item.category || "";
      if (section === "fixedExpenses") entry.due_date = item.dueDate || null;
      else {
        entry.payment_date = item.date || null;
        if (!entry.reservation_id) entry.origin = item.linkedToReservation === "sim" ? "reserva" : "manual";
      }
    }
  }
  try {
    const supabase = await getSupabaseClient();
    const session = await supabase.auth.getSession();
    if (!currentSession() || session.error || !session.data?.session) throw new Error("Entre com uma sessão online válida.");
    financeMutationVersion += 1;
    const { data, error } = await supabase.rpc("mutate_finance_entry", {
      p_operation_id: operationId, p_action: action, p_entry: entry, p_expected: baseline || null,
    });
    if (error) throw error;
    if (!currentSession()) throw new Error("Sessão encerrada. Confira o resultado online antes de repetir.");
    if (data?.ok !== true || data.operation_id !== operationId || data.entry_id !== item.id || data.action !== action
      || (action === "delete" ? data.entry !== null : data.entry?.id !== item.id)) {
      throw new Error("Resposta financeira não confirmada. Confira o resultado online antes de repetir.");
    }
    financeMutationVersion += 1;
    try {
      const raw = JSON.parse(window.localStorage.getItem(FINANCE_STORAGE_KEY) || JSON.stringify(emptyFinance));
      if (!raw || Object.keys(emptyFinance).some(key => !Array.isArray(raw[key]))) throw new Error("Cache inválido.");
      const linked = data.entry ? mapFinanceFromSupabase([data.entry]) : emptyFinance;
      const next = Object.fromEntries(Object.keys(emptyFinance).map(key => [key, [
        ...raw[key].filter(value => value.id !== item.id), ...linked[key],
      ]]));
      writeValue(FINANCE_STORAGE_KEY, next);
      return { ok: true, finance: next };
    } catch {
      return { ok: false, serverConfirmed: true, error: new Error("Operação confirmada, mas o cache não foi atualizado. Recarregue os dados; não limpe o armazenamento.") };
    }
  } catch (error) {
    return { ok: false, error: new Error(error?.message || "Não foi possível confirmar a gravação. Confira a conexão e repita a mesma operação.") };
  }
}

export function getContracts() {
  if (useOnlineDatabase) {
    return getOnlineContracts();
  }

  return sanitizeList(readList(CONTRACTS_STORAGE_KEY), "contratos");
}

export function saveContracts(data) {
  if (useOnlineDatabase) {
    saveOnlineContracts(data);
    return;
  }

  writeValue(CONTRACTS_STORAGE_KEY, sanitizeList(data, "contratos"));
}

export function deleteContract(contractId) {
  if (!contractId) {
    return;
  }

  const contracts = sanitizeList(readList(CONTRACTS_STORAGE_KEY), "contratos")
    .filter((contract) => contract.id !== contractId);

  contractsMutationVersion += 1;
  writeValue(CONTRACTS_STORAGE_KEY, contracts);

  if (useOnlineDatabase) {
    deleteOnlineContract(contractId);
  }
}

export async function refreshOnlineData() {
  if (!useOnlineDatabase) {
    return;
  }

  await refreshOnlineDataFromSupabase();
}

export async function findContractByToken(token) {
  const normalizedToken = token?.trim();

  if (!normalizedToken) {
    return null;
  }

  const localContract = sanitizeList(readList(CONTRACTS_STORAGE_KEY), "contratos")
    .find((contract) => contract.token === normalizedToken);

  if (localContract) {
    return localContract;
  }

  if (!useOnlineDatabase) {
    return null;
  }

  return findOnlineContractByToken(normalizedToken);
}

export function saveContract(contract) {
  if (!contract?.id) {
    return;
  }

  storeContractLocally(contract);

  if (useOnlineDatabase) {
    upsertSingleContractToSupabase(contract);
  }
}

export async function saveContractConfirmed(contract) {
  if (!contract?.id) {
    return { ok: false, error: new Error("Contrato sem identificador.") };
  }

  storeContractLocally(contract);

  if (!useOnlineDatabase) {
    return { ok: true, error: null };
  }

  return upsertSingleContractToSupabase(contract);
}

function storeContractLocally(contract) {
  const contracts = sanitizeList(readList(CONTRACTS_STORAGE_KEY), "contratos");
  const exists = contracts.some((item) => item.id === contract.id);
  const nextContracts = exists
    ? contracts.map((item) => (item.id === contract.id ? contract : item))
    : [contract, ...contracts];

  contractsMutationVersion += 1;
  writeValue(CONTRACTS_STORAGE_KEY, nextContracts);
}

export function getSettings() {
  return readValue(SETTINGS_STORAGE_KEY, {});
}

export function saveSettings(data) {
  writeValue(SETTINGS_STORAGE_KEY, data);
}

export function getOwnerSignature() {
  return readValue(OWNER_SIGNATURE_STORAGE_KEY, null);
}

export function saveOwnerSignature(signature) {
  writeValue(OWNER_SIGNATURE_STORAGE_KEY, signature);
}

export function removeOwnerSignature() {
  window.localStorage.removeItem(OWNER_SIGNATURE_STORAGE_KEY);
}

export async function clearAllData({ keepOwnerSignature = false } = {}) {
  if (useOnlineDatabase) {
    logSupabaseTableDiagnostics();
    await clearSupabaseTables([
      "generated_contracts",
      "finance_entries",
      "reservations",
      "clients",
    ]);
  }

  clearLocalSystemData({ keepOwnerSignature });
  resetDataSyncState();
}

export async function subscribeToRealtimeChanges(onChange) {
  const currentSession = captureAdminSession();
  if (!useOnlineDatabase || realtimeChannel) {
    return () => {};
  }

  const supabase = await getSupabaseClient();
  if (!currentSession()) return () => {};
  realtimeChannel = supabase
    .channel("sitio-sao-jorge-realtime")
    .on("postgres_changes", { event: "*", schema: "public", table: "clients" }, handleRealtimeChange)
    .on("postgres_changes", { event: "*", schema: "public", table: "reservations" }, handleRealtimeChange)
    .on("postgres_changes", { event: "*", schema: "public", table: "finance_entries" }, handleRealtimeChange)
    .on("postgres_changes", { event: "*", schema: "public", table: "generated_contracts" }, handleRealtimeChange)
    .subscribe((status) => {
      console.log("Status Supabase Realtime:", status);
    });

  const ownedChannel = realtimeChannel;
  return () => {
    supabase.removeChannel(ownedChannel);
    if (realtimeChannel === ownedChannel) {
      realtimeChannel = null;
    }
  };

  async function handleRealtimeChange(payload) {
    if (!currentSession()) return;
    await refreshOnlineDataFromSupabase();
    if (currentSession()) onChange?.(payload);
  }
}

function readList(key) {
  const value = readValue(key, []);

  return Array.isArray(value) ? value : [];
}

function readValue(key, fallback) {
  if (!canAccessAdminData()) return fallback;
  try {
    const stored = window.localStorage.getItem(key);

    return stored ? JSON.parse(stored) : fallback;
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar clientes:", error);
    return fallback;
  }
}

function writeValue(key, value) {
  if (!canAccessAdminData()) return;
  window.localStorage.setItem(key, JSON.stringify(value));
}

async function refreshOnlineDataFromSupabase() {
  await Promise.all([
    syncClientsFromSupabase(readList(CLIENTS_STORAGE_KEY), clientsMutationVersion, true),
    syncReservationsFromSupabase(readList(RESERVATIONS_STORAGE_KEY), reservationsMutationVersion, true),
    syncFinanceFromSupabase(normalizeFinance(readValue(FINANCE_STORAGE_KEY, emptyFinance)), financeMutationVersion, true),
    syncContractsFromSupabase(readList(CONTRACTS_STORAGE_KEY), contractsMutationVersion, true),
  ]);
}

function clearLocalSystemData({ keepOwnerSignature = false } = {}) {
  [
    CLIENTS_STORAGE_KEY,
    RESERVATIONS_STORAGE_KEY,
    FINANCE_STORAGE_KEY,
    CONTRACTS_STORAGE_KEY,
  ].forEach((key) => window.localStorage.removeItem(key));

  if (!keepOwnerSignature) {
    window.localStorage.removeItem(OWNER_SIGNATURE_STORAGE_KEY);
  }
}

function resetDataSyncState() {
  hasLoadedFinanceFromSupabase = true;
  hasLoadedClientsFromSupabase = true;
  hasLoadedReservationsFromSupabase = true;
  hasLoadedContractsFromSupabase = true;
  clientsMutationVersion += 1;
  reservationsMutationVersion += 1;
  financeMutationVersion += 1;
  contractsMutationVersion += 1;
}

async function clearSupabaseTables(tableNames) {
  const supabase = await getSupabaseClient();

  for (const tableName of tableNames) {
    console.log(`Iniciando limpeza da tabela Supabase: ${tableName}`);

    const { data, error } = await supabase
      .from(tableName)
      .delete()
      .gte("created_at", "1900-01-01")
      .select("id");

    console.log(`Resultado da limpeza da tabela ${tableName}:`, {
      tableName,
      data,
      error,
    });

    if (error) {
      console.error(`Erro detalhado ao limpar tabela ${tableName} no Supabase:`, {
        tableName,
        data,
        error,
        message: error.message,
        code: error.code,
        details: error.details,
        hint: error.hint,
      });
      throw error;
    }

    console.log(`Tabela ${tableName} limpa no Supabase.`);
  }

  console.log("sincronizacao concluida");
}

function logSupabaseTableDiagnostics() {
  console.log("Diagnóstico de nomes de tabelas usados na limpeza total:", {
    clients: { usadoNaLimpeza: true },
    reservations: { usadoNaLimpeza: true },
    finance_entries: { usadoNaLimpeza: true },
    generated_contracts: { usadoNaLimpeza: true },
  });
}

function getOnlineClients() {
  const localClients = sanitizeList(readList(CLIENTS_STORAGE_KEY), "clientes");

  syncClientsFromSupabase(localClients, clientsMutationVersion);

  return localClients;
}

function saveOnlineClients(data) {
  const previousLocalClients = readList(CLIENTS_STORAGE_KEY);
  const clients = sanitizeList(data, "clientes");

  clientsMutationVersion += 1;
  writeValue(CLIENTS_STORAGE_KEY, clients);

  if (!clients.length && !previousLocalClients.length && !hasLoadedClientsFromSupabase) {
    return;
  }

  if (!clients.length && previousLocalClients.length) {
    console.warn("Sincronização de clientes ignorada para evitar exclusão em massa sem ação explícita.");
    return;
  }

  syncClientsToSupabase(clients);
}

function getOnlineReservations() {
  const localReservations = sanitizeList(readList(RESERVATIONS_STORAGE_KEY), "reservas");

  syncReservationsFromSupabase(localReservations, reservationsMutationVersion);

  return localReservations;
}

function saveOnlineReservations(_data) {
  throw new Error("Sincronização destrutiva de reservas desativada.");
}

function getOnlineFinance() {
  const localFinance = sanitizeFinance(normalizeFinance(readValue(FINANCE_STORAGE_KEY, emptyFinance)));

  syncFinanceFromSupabase(localFinance, financeMutationVersion);

  return localFinance;
}

function getOnlineContracts() {
  const localContracts = sanitizeList(readList(CONTRACTS_STORAGE_KEY), "contratos");

  syncContractsFromSupabase(localContracts, contractsMutationVersion);

  return localContracts;
}

function saveOnlineContracts(data) {
  const previousLocalContracts = readList(CONTRACTS_STORAGE_KEY);
  const contracts = sanitizeList(data, "contratos");

  contractsMutationVersion += 1;
  writeValue(CONTRACTS_STORAGE_KEY, contracts);

  if (!contracts.length && !previousLocalContracts.length && !hasLoadedContractsFromSupabase) {
    return;
  }

  syncContractsToSupabase(contracts);
}

async function getSupabaseClient() {
  const currentSession = captureAdminSession();
  if (!canAccessAdminData()) throw new Error("Sessao administrativa encerrada.");
  const { supabase } = await import("./supabaseClient.js");
  if (!currentSession()) throw new Error("Sessao administrativa encerrada.");

  return supabase;
}

async function syncClientsFromSupabase(localClients = [], mutationVersion = clientsMutationVersion, forceReplace = false) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    const { data, error } = await supabase
      .from("clients")
      .select("id,name,phone,cpf_cnpj,address,city,notes,created_at")
      .order("created_at", { ascending: true });

    if (error) {
      console.error("Erro ao buscar clientes no Supabase:", error);
      return;
    }

    if (!Array.isArray(data)) {
      return;
    }

    if (!currentSession()) return;
    const clients = sanitizeList(data.map(mapClientFromSupabase), "clientes");
    hasLoadedClientsFromSupabase = true;

    if (mutationVersion !== clientsMutationVersion) {
      return;
    }

    if (forceReplace || clients.length || !localClients.length) {
      writeValue(CLIENTS_STORAGE_KEY, clients);
    }

    console.log("Clientes carregados do Supabase:", clients.length);
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar clientes:", error);
    // Mantém o fallback em localStorage se o Supabase estiver indisponível.
  }
}

async function syncClientsToSupabase(clients) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    if (!currentSession()) return;
    const normalizedClients = Array.isArray(clients)
      ? clients.map(mapClientToSupabase)
      : [];

    if (normalizedClients.length) {
      if (!currentSession()) return;

      const { data, error } = await supabase
        .from("clients")
        .upsert(normalizedClients, { onConflict: "id" })
        .select("id,name,phone,cpf_cnpj,address,city,notes,created_at");

      if (!currentSession()) return;

      if (error) {
        console.error("ERRO CLIENTE:", error);
        window.alert("Erro ao salvar cliente no banco online. O cliente continuará visível neste navegador.");
        return;
      }
    }

    console.log("Itens salvos no Supabase:", normalizedClients.length);
    console.log("sincronizacao concluida");
  } catch (error) {
    console.error("Erro ao conectar com Supabase para salvar clientes:", error);
    // Mantém os dados locais se o Supabase estiver indisponível.
  }
}

async function syncReservationsFromSupabase(localReservations = [], mutationVersion = reservationsMutationVersion, forceReplace = false) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    const { data, error } = await supabase
      .from("reservations")
      .select("id,client_id,client_name,start_date,start_time,end_date,end_time,event_type,total_value,deposit_value,remaining_value,payment_method,payment_status,reservation_status,notes,created_at")
      .order("created_at", { ascending: true });

    if (error) {
      console.error("Erro ao buscar reservas no Supabase:", error);
      return;
    }

    if (!Array.isArray(data)) {
      return;
    }

    if (!currentSession()) return;
    const reservations = sanitizeList(data.map(mapReservationFromSupabase), "reservas");
    hasLoadedReservationsFromSupabase = true;

    if (mutationVersion !== reservationsMutationVersion) {
      return;
    }

    if (forceReplace || reservations.length || !localReservations.length) {
      writeValue(RESERVATIONS_STORAGE_KEY, reservations);
    }

    console.log("Reservas carregadas do Supabase:", reservations.length);
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar reservas:", error);
    // Mantém o fallback em localStorage se o Supabase estiver indisponível.
  }
}

async function syncReservationsToSupabase(reservations) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    if (!currentSession()) return;
    const normalizedReservations = Array.isArray(reservations)
      ? reservations.map(mapReservationToSupabase)
      : [];

    const { data: existingReservations, error: listError } = await supabase
      .from("reservations")
      .select("id");

    if (listError) {
      console.error("Erro ao listar reservas no Supabase para limpeza:", listError);
      return;
    }

    if (!currentSession()) return;
    const currentIds = new Set(normalizedReservations.map((reservation) => reservation.id));
    const idsToDelete = (existingReservations || [])
      .map((reservation) => reservation.id)
      .filter((id) => id && !currentIds.has(id));

    if (idsToDelete.length) {
      const { error: deleteError } = await supabase
        .from("reservations")
        .delete()
        .in("id", idsToDelete);

      if (deleteError) {
        console.error("Erro ao excluir reservas no Supabase:", deleteError);
        return;
      }
    }

    console.log("item removido do Supabase:", idsToDelete);

    if (normalizedReservations.length) {
      if (!currentSession()) return;
      const { error } = await supabase
        .from("reservations")
        .upsert(normalizedReservations, { onConflict: "id" });

      if (error) {
        console.error("Erro ao salvar reservas no Supabase:", error);
        return;
      }
    }

    console.log("Itens salvos no Supabase:", normalizedReservations.length);
    console.log("sincronizacao concluida");
  } catch (error) {
    console.error("Erro ao conectar com Supabase para salvar reservas:", error);
    // Mantém os dados locais se o Supabase estiver indisponível.
  }
}

async function syncFinanceFromSupabase(localFinance = emptyFinance, mutationVersion = financeMutationVersion, forceReplace = false) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    const { data, error } = await supabase
      .from("finance_entries")
      .select("id,reservation_id,client_id,client_name,type,origin,description,amount,status,payment_method,payment_date,due_date,category,notes,created_at")
      .order("created_at", { ascending: true });

    if (error) {
      console.error("Erro ao buscar financeiro no Supabase:", error);
      return;
    }

    if (!Array.isArray(data)) {
      return;
    }

    if (!currentSession()) return;
    const finance = sanitizeFinance(mapFinanceFromSupabase(data));
    const hasRemoteData = hasFinanceItems(finance);
    const hasLocalData = hasFinanceItems(localFinance);

    hasLoadedFinanceFromSupabase = true;

    if (mutationVersion !== financeMutationVersion) {
      return;
    }

    if (forceReplace || hasRemoteData || !hasLocalData) {
      writeValue(FINANCE_STORAGE_KEY, finance);
    }

    console.log("Lançamentos financeiros carregados do Supabase:", data.length);
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar financeiro:", error);
    // Mantém o fallback em localStorage se o Supabase estiver indisponível.
  }
}

async function syncContractsFromSupabase(localContracts = [], mutationVersion = contractsMutationVersion, forceReplace = false) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    const { data, error } = await supabase
      .from("generated_contracts")
      .select("id,reservation_id,client_id,client_name,contract_model_id,status,token,contract_text,owner_signature,client_signature,signed_at,generated_at,created_at,signer_ip,signer_user_agent,signer_timezone,signer_language,signer_platform,signature_token")
      .order("created_at", { ascending: true });

    if (error) {
      console.error("Erro ao buscar contratos no Supabase:", error);
      return;
    }

    if (!Array.isArray(data)) {
      return;
    }

    if (!currentSession()) return;
    const remoteContracts = sanitizeList(data.map(mapContractFromSupabase), "contratos");
    const contracts = mergeContractsPreservingHistory(remoteContracts, localContracts);
    hasLoadedContractsFromSupabase = true;

    if (mutationVersion !== contractsMutationVersion) {
      return;
    }

    if (forceReplace || contracts.length || !localContracts.length) {
      writeValue(CONTRACTS_STORAGE_KEY, contracts);
    }

    console.log("Contratos carregados do Supabase:", remoteContracts.length);
    console.log("Contratos históricos preservados localmente:", contracts.length - remoteContracts.length);
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar contratos:", error);
    // Mantém o fallback em localStorage se o Supabase estiver indisponível.
  }
}

function mergeContractsPreservingHistory(remoteContracts, localContracts) {
  const merged = new Map();

  sanitizeList(localContracts, "contratos").forEach((contract) => {
    const key = contract.id || contract.token;

    if (key) {
      merged.set(key, contract);
    }
  });

  sanitizeList(remoteContracts, "contratos").forEach((contract) => {
    const key = contract.id || contract.token;

    if (key) {
      merged.set(key, contract);
    }
  });

  return Array.from(merged.values());
}

async function syncContractsToSupabase(contracts) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    if (!currentSession()) return;
    const normalizedContracts = Array.isArray(contracts)
      ? contracts.map(mapContractToSupabase)
      : [];

    if (normalizedContracts.length) {
      const { error } = await supabase
        .from("generated_contracts")
        .upsert(normalizedContracts, { onConflict: "id" });

      if (error) {
        console.error("Erro ao salvar contratos no Supabase:", error);
        return;
      }
    }

    console.log("Itens salvos no Supabase:", normalizedContracts.length);
    console.log("sincronizacao concluida");
  } catch (error) {
    console.error("Erro ao conectar com Supabase para salvar contratos:", error);
    // Mantém os dados locais se o Supabase estiver indisponível.
  }
}

async function deleteOnlineContract(contractId) {
  try {
    const supabase = await getSupabaseClient();
    const { error } = await supabase
      .from("generated_contracts")
      .delete()
      .eq("id", contractId);

    if (error) {
      console.error("Erro ao excluir contrato no Supabase:", error);
      return;
    }

    console.log("Contrato removido do Supabase:", contractId);
  } catch (error) {
    console.error("Erro ao conectar com Supabase para excluir contrato:", error);
  }
}

async function findOnlineContractByToken(token) {
  const currentSession = captureAdminSession();
  try {
    const supabase = await getSupabaseClient();
    const { data, error } = await supabase
      .from("generated_contracts")
      .select("id,reservation_id,client_id,client_name,contract_model_id,status,token,contract_text,owner_signature,client_signature,signed_at,generated_at,created_at,signer_ip,signer_user_agent,signer_timezone,signer_language,signer_platform,signature_token")
      .eq("token", token)
      .maybeSingle();

    if (error) {
      console.error("Erro ao buscar contrato por token no Supabase:", error);
      return null;
    }

    if (!data) {
      return null;
    }

    if (!currentSession()) return null;
    const contract = mapContractFromSupabase(data);
    storeContractLocally(contract);

    return contract;
  } catch (error) {
    console.error("Erro ao conectar com Supabase para buscar contrato por token:", error);
    return null;
  }
}

async function upsertSingleContractToSupabase(contract) {
  try {
    const supabase = await getSupabaseClient();
    const { error } = await supabase
      .from("generated_contracts")
      .upsert(mapContractToSupabase(contract), { onConflict: "id" });

    if (error) {
      console.error("Erro ao salvar contrato no Supabase:", error);
      return { ok: false, error };
    }

    console.log("Itens salvos no Supabase:", 1);
    console.log("sincronizacao concluida");
    return { ok: true, error: null };
  } catch (error) {
    console.error("Erro ao conectar com Supabase para salvar contrato:", error);
    return { ok: false, error };
  }
}

function mapClientToSupabase(client) {
  return {
    id: client.id,
    name: client.name ?? client.nome ?? "",
    phone: client.phone ?? client.telefone ?? client.whatsapp ?? "",
    cpf_cnpj: client.document ?? client.cpfCnpj ?? client.cpf_cnpj ?? client.cpf ?? client.cnpj ?? "",
    address: client.address ?? client.endereco ?? "",
    city: client.city ?? client.cidade ?? "",
    notes: client.notes ?? client.observacoes ?? "",
  };
}

function mapClientFromSupabase(client) {
  return {
    id: client.id,
    name: client.name ?? "",
    phone: client.phone ?? "",
    document: client.cpf_cnpj ?? "",
    address: client.address ?? "",
    city: client.city ?? "",
    notes: client.notes ?? "",
    createdAt: client.created_at ?? "",
  };
}

function mapReservationToSupabase(reservation) {
  const totalValue = Number(reservation.totalValue ?? reservation.total_value ?? 0);
  const depositValue = Number(reservation.depositValue ?? reservation.deposit_value ?? 0);
  const remainingValue = Number(
    reservation.remainingValue
      ?? reservation.remaining_value
      ?? Math.max(totalValue - depositValue, 0),
  );

  return {
    id: reservation.id,
    client_id: reservation.clientId ?? reservation.client_id ?? "",
    client_name: reservation.clientName ?? reservation.client_name ?? "",
    start_date: reservation.dataEntrada ?? reservation.start_date ?? null,
    start_time: reservation.horaEntrada ?? reservation.start_time ?? null,
    end_date: reservation.dataSaida ?? reservation.end_date ?? null,
    end_time: reservation.horaSaida ?? reservation.end_time ?? null,
    event_type: reservation.eventType ?? reservation.event_type ?? "",
    total_value: totalValue,
    deposit_value: depositValue,
    remaining_value: remainingValue,
    payment_method: reservation.paymentMethod ?? reservation.payment_method ?? "",
    payment_status: reservation.paymentStatus ?? reservation.payment_status ?? "",
    reservation_status: reservation.reservationStatus ?? reservation.reservation_status ?? "",
    notes: reservation.notes ?? "",
  };
}

function mapReservationFromSupabase(reservation) {
  return {
    id: reservation.id,
    clientId: reservation.client_id ?? "",
    clientName: reservation.client_name ?? "",
    dataEntrada: reservation.start_date ?? "",
    horaEntrada: normalizeTime(reservation.start_time),
    dataSaida: reservation.end_date ?? "",
    horaSaida: normalizeTime(reservation.end_time),
    eventType: reservation.event_type ?? "",
    totalValue: Number(reservation.total_value ?? 0),
    depositValue: Number(reservation.deposit_value ?? 0),
    remainingValue: Number(reservation.remaining_value ?? 0),
    paymentMethod: reservation.payment_method ?? "",
    paymentStatus: reservation.payment_status ?? "",
    reservationStatus: reservation.reservation_status ?? "",
    notes: reservation.notes ?? "",
    createdAt: reservation.created_at ?? "",
  };
}

function mapContractToSupabase(contract) {
  return {
    id: contract.id,
    reservation_id: contract.reservationId ?? contract.reservation_id ?? "",
    client_id: contract.clientId ?? contract.client_id ?? "",
    client_name: contract.client ?? contract.clientName ?? contract.client_name ?? "",
    contract_model_id: contract.templateId ?? contract.contractModelId ?? contract.contract_model_id ?? "",
    status: contract.status ?? "gerado",
    token: contract.token ?? "",
    contract_text: contract.content ?? contract.contractText ?? contract.contract_text ?? "",
    owner_signature: serializeSignature(contract.ownerSignature ?? contract.owner_signature ?? null),
    client_signature: contract.clientSignature ?? contract.client_signature ?? null,
    signed_at: contract.signedAt ?? contract.signed_at ?? null,
    signer_ip: contract.signerIp ?? contract.signer_ip ?? "",
    signer_user_agent: contract.signerUserAgent ?? contract.signer_user_agent ?? "",
    signer_timezone: contract.signerTimezone ?? contract.signer_timezone ?? "",
    signer_language: contract.signerLanguage ?? contract.signer_language ?? "",
    signer_platform: contract.signerPlatform ?? contract.signer_platform ?? "",
    signature_token: contract.signatureToken ?? contract.signature_token ?? contract.token ?? "",
    generated_at: contract.generatedAt ?? contract.generated_at ?? null,
  };
}

function mapContractFromSupabase(contract) {
  return {
    id: contract.id,
    reservationId: contract.reservation_id ?? "",
    clientId: contract.client_id ?? "",
    client: contract.client_name ?? "",
    clientName: contract.client_name ?? "",
    reservation: contract.reservation_id ? `Reserva ${contract.reservation_id}` : "Reserva não informada",
    templateId: contract.contract_model_id ?? "",
    contractModelId: contract.contract_model_id ?? "",
    status: contract.status ?? "gerado",
    token: contract.token ?? "",
    content: contract.contract_text ?? "",
    contractText: contract.contract_text ?? "",
    ownerSignature: parseSignature(contract.owner_signature),
    clientSignature: contract.client_signature ?? null,
    signedAt: contract.signed_at ?? "",
    signerIp: contract.signer_ip ?? "",
    signerUserAgent: contract.signer_user_agent ?? "",
    signerTimezone: contract.signer_timezone ?? "",
    signerLanguage: contract.signer_language ?? "",
    signerPlatform: contract.signer_platform ?? "",
    signatureToken: contract.signature_token ?? contract.token ?? "",
    generatedAt: contract.generated_at ?? contract.created_at ?? "",
    createdAt: contract.created_at ?? "",
  };
}

function normalizeFinance(finance = emptyFinance) {
  return {
    revenues: Array.isArray(finance.revenues) ? finance.revenues : [],
    fixedExpenses: Array.isArray(finance.fixedExpenses) ? finance.fixedExpenses : [],
    variableExpenses: Array.isArray(finance.variableExpenses) ? finance.variableExpenses : [],
  };
}

function sanitizeList(items, context) {
  const list = Array.isArray(items) ? items : [];

  // Dados mockados não devem ser carregados automaticamente em produção.
  return list.filter((item) => !isDemoRecord(item, context));
}

function sanitizeFinance(finance = emptyFinance) {
  const normalizedFinance = normalizeFinance(finance);

  return {
    revenues: sanitizeList(normalizedFinance.revenues, "financeiro"),
    fixedExpenses: sanitizeList(normalizedFinance.fixedExpenses, "financeiro"),
    variableExpenses: sanitizeList(normalizedFinance.variableExpenses, "financeiro"),
  };
}

function isDemoRecord(record, context) {
  if (!record || typeof record !== "object") {
    return false;
  }

  const searchableText = Object.entries(record)
    .filter(([, value]) => typeof value === "string" || typeof value === "number")
    .map(([key, value]) => `${key}:${String(value).toLowerCase()}`)
    .join(" ");

  if (demoRecordTerms.some((term) => searchableText.includes(term))) {
    console.warn(`Registro de demonstração ignorado em ${context}:`, record);
    return true;
  }

  const explicitDemoFlags = ["mock", "fake", "demo", "sample", "seed"];

  return explicitDemoFlags.some((flag) => searchableText.includes(`${flag}:true`));
}

function hasFinanceItems(finance = emptyFinance) {
  const normalizedFinance = normalizeFinance(finance);

  return Boolean(
    normalizedFinance.revenues.length
    || normalizedFinance.fixedExpenses.length
    || normalizedFinance.variableExpenses.length,
  );
}

function mapFinanceToSupabase(finance) {
  const normalizedFinance = normalizeFinance(finance);

  return [
    ...normalizedFinance.revenues.map((entry) => mapFinanceEntryToSupabase(entry, "receita")),
    ...normalizedFinance.fixedExpenses.map((entry) => mapFinanceEntryToSupabase(entry, "gasto_fixo")),
    ...normalizedFinance.variableExpenses.map((entry) => mapFinanceEntryToSupabase(entry, "gasto_variavel")),
  ];
}

function mapFinanceEntryToSupabase(entry, fallbackType) {
  const type = entry.type ?? fallbackType;
  const isFixedExpense = fallbackType === "gasto_fixo";
  const paymentDate = entry.paymentDate ?? entry.payment_date ?? entry.date ?? null;
  const dueDate = entry.dueDate ?? entry.due_date ?? (isFixedExpense ? entry.date : null);
  const origin = entry.origin
    ?? (entry.linkedToReservation === "sim" ? "reserva" : "manual");

  return {
    id: entry.id,
    reservation_id: entry.reservationId ?? entry.reservation_id ?? "",
    client_id: entry.clientId ?? entry.client_id ?? "",
    client_name: entry.clientName ?? entry.client_name ?? entry.client ?? entry.reference ?? "",
    type,
    origin,
    description: entry.description ?? "",
    amount: Number(entry.amount ?? entry.value ?? 0),
    status: entry.status ?? "",
    payment_method: entry.paymentMethod ?? entry.payment_method ?? "",
    payment_date: paymentDate,
    due_date: dueDate,
    category: entry.category ?? "",
    notes: entry.notes ?? "",
  };
}

function mapFinanceFromSupabase(entries = []) {
  return entries.reduce((finance, entry) => {
    const type = normalizeFinanceType(entry.type);

    if (type === "receita") {
      finance.revenues.push(mapRevenueFromSupabase(entry));
      return finance;
    }

    if (type === "gasto_fixo") {
      finance.fixedExpenses.push(mapFixedExpenseFromSupabase(entry));
      return finance;
    }

    finance.variableExpenses.push(mapVariableExpenseFromSupabase(entry));
    return finance;
  }, {
    revenues: [],
    fixedExpenses: [],
    variableExpenses: [],
  });
}

function mapRevenueFromSupabase(entry) {
  return {
    serverSnapshot: { ...entry },
    id: entry.id,
    type: entry.type ?? "receita",
    origin: entry.origin ?? "manual",
    reservationId: entry.reservation_id ?? "",
    clientId: entry.client_id ?? "",
    clientName: entry.client_name ?? "",
    description: entry.description ?? "",
    reference: entry.client_name || entry.reservation_id || entry.description || "",
    date: entry.payment_date ?? "",
    value: Number(entry.amount ?? 0),
    paymentMethod: entry.payment_method ?? "",
    status: entry.status ?? "pendente",
    notes: entry.notes ?? "",
    createdAt: entry.created_at ?? "",
  };
}

function mapFixedExpenseFromSupabase(entry) {
  return {
    serverSnapshot: { ...entry },
    id: entry.id,
    type: entry.type ?? "gasto_fixo",
    origin: entry.origin ?? "manual",
    description: entry.description ?? "",
    category: entry.category ?? "",
    dueDate: entry.due_date ?? "",
    value: Number(entry.amount ?? 0),
    status: entry.status ?? "pendente",
    notes: entry.notes ?? "",
    createdAt: entry.created_at ?? "",
  };
}

function mapVariableExpenseFromSupabase(entry) {
  return {
    serverSnapshot: { ...entry },
    id: entry.id,
    type: entry.type ?? "gasto_variavel",
    origin: entry.origin ?? "manual",
    reservationId: entry.reservation_id ?? "",
    description: entry.description ?? "",
    category: entry.category ?? "",
    date: entry.payment_date ?? "",
    value: Number(entry.amount ?? 0),
    linkedToReservation: entry.reservation_id || entry.origin === "reserva" ? "sim" : "não",
    status: entry.status ?? "pendente",
    notes: entry.notes ?? "",
    createdAt: entry.created_at ?? "",
  };
}

function normalizeFinanceType(type) {
  if (["receita", "revenue", "entrada"].includes(type)) {
    return "receita";
  }

  if (["gasto_fixo", "fixedExpense", "fixed_expense"].includes(type)) {
    return "gasto_fixo";
  }

  return "gasto_variavel";
}

function serializeSignature(signature) {
  if (!signature) {
    return null;
  }

  return typeof signature === "string" ? signature : JSON.stringify(signature);
}

function parseSignature(signature) {
  if (!signature || typeof signature !== "string") {
    return signature ?? null;
  }

  try {
    return JSON.parse(signature);
  } catch {
    return { image: signature };
  }
}

function normalizeTime(value) {
  return value ? String(value).slice(0, 5) : "";
}



