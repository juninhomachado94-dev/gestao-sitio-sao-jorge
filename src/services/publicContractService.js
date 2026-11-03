import { getPublicContractClient } from "./supabaseClient.js";

const tokenPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function mapPublicContract(row, token) {
  let ownerSignature = row.owner_signature;
  if (typeof ownerSignature === "string") {
    try { ownerSignature = JSON.parse(ownerSignature); } catch { ownerSignature = null; }
  }
  return { token, client: row.client_name, reservation: "Contrato de locacao",
    content: row.contract_text, contractText: row.contract_text, status: row.status,
    ownerSignature, clientSignature: row.client_signature, signedAt: row.signed_at,
    contentHash: row.content_hash };
}

export async function readPublicContract(token) {
  if (!tokenPattern.test(token ?? "")) return null;
  const { data, error } = await getPublicContractClient().rpc("read_public_contract", { p_token: token });
  if (error) throw new Error("Nao foi possivel carregar o contrato. Tente novamente.");
  return data ? mapPublicContract(data, token) : null;
}

export async function signPublicContract(token, signature, contentHash, evidence = {}) {
  if (!tokenPattern.test(token ?? "")) return { ok: false, error: new Error("Contrato nao encontrado.") };
  const { data, error } = await getPublicContractClient().rpc("sign_public_contract", {
    p_token: token, p_signature: signature, p_content_hash: contentHash,
    p_accepted: true, p_evidence: {
      user_agent: evidence.signerUserAgent ?? "", timezone: evidence.signerTimezone ?? "",
      language: evidence.signerLanguage ?? "", platform: evidence.signerPlatform ?? "",
    },
  });
  if (error || !data) return { ok: false, error: new Error("Assinatura nao confirmada. Reabra o contrato e confira antes de tentar novamente.") };
  return { ok: true, contract: mapPublicContract(data, token) };
}
