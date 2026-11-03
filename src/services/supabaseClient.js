import { createClient } from "https://cdn.jsdelivr.net/npm/@supabase/supabase-js/+esm";
import { adminScopedFetch } from "./adminSessionScope.js";

const SUPABASE_URL = "https://ovanmgfqzfohwxyxrqsr.supabase.co";
const SUPABASE_ANON_KEY = "sb_publishable_4YtCqhT_xmbA5LEvN2YtuA_IqzUYaVb";

export const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { global: { fetch: adminScopedFetch } });

// Public signing must never reuse an administrative session or local cache.
let publicClient;
export function getPublicContractClient() {
  publicClient ??= createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false,
      storageKey: "sitio-public-contract-rpc" },
  });
  return { rpc: (...args) => publicClient.rpc(...args) };
}

export async function testSupabaseConnection() {
  const { data, error } = await supabase.from("clients").select("*").limit(1);

  return { data, error };
}
