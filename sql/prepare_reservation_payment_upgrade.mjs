import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { resolve } from "node:path";

// Emits SQL only. Never connects to a database or installs anything.
export function buildPaymentUpgrade() {
  const path = fileURLToPath(new URL("./save_reservation_transaction.sql", import.meta.url));
  const source = readFileSync(path, "utf8").replace(/\r\n/g, "\n");
  const originalGuard = `  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname='save_reservation_transaction') THEN
    RAISE EXCEPTION 'Existing reservation function found. Inspect definition and ACL before installation.';
  END IF;`;
  if (!source.includes(originalGuard) || !source.startsWith("-- Preparacao local.")) {
    throw new Error("Installation source changed; review upgrade generator before use.");
  }
  const reviewedGuard = `  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
      WHERE n.nspname='public' AND p.proname='save_reservation_transaction')<>1
    OR NOT EXISTS (SELECT 1 FROM pg_proc p
      WHERE p.oid=to_regprocedure('public.save_reservation_transaction(jsonb,jsonb)')
      AND md5(p.prosrc)='52f6f713182565a782f6bd6807df9eba'
      AND p.proargnames=ARRAY['p_reservation','p_expected_reservation']::text[]
      AND p.prorettype='jsonb'::regtype AND p.prokind='f' AND NOT p.prosecdef
      AND pg_get_userbyid(p.proowner)='postgres'
      AND p.proconfig=ARRAY['search_path=pg_catalog, public']::text[])
    OR NOT has_function_privilege('authenticated','public.save_reservation_transaction(jsonb,jsonb)','EXECUTE')
    OR has_function_privilege('anon','public.save_reservation_transaction(jsonb,jsonb)','EXECUTE')
    OR has_function_privilege('service_role','public.save_reservation_transaction(jsonb,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'Installed function differs from reviewed baseline. No replacement authorized.';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
    WHERE p.oid='public.save_reservation_transaction(jsonb,jsonb)'::regprocedure
      AND (a.grantee NOT IN (p.proowner,(SELECT oid FROM pg_roles WHERE rolname='authenticated'))
        OR (a.grantee<>p.proowner AND a.is_grantable))) THEN
    RAISE EXCEPTION 'Installed function ACL differs from reviewed allowlist.';
  END IF;`;
  return source.replace(originalGuard, reviewedGuard)
    .replace("CREATE FUNCTION public.save_reservation_transaction(", "CREATE OR REPLACE FUNCTION public.save_reservation_transaction(");
}

export function buildSafeFinanceUpgrade() {
  const finance = readFileSync(new URL("./mutate_finance_entry.sql", import.meta.url), "utf8").replace(/\r\n/g, "\n");
  const body = finance.match(/^--[^\n]*\nBEGIN;([\s\S]*)\nCOMMIT;\s*$/);
  const reservation = buildPaymentUpgrade();
  if (!body || !/\nCOMMIT;\s*$/.test(reservation)) throw new Error("Unexpected transaction boundaries; review bundle.");
  return reservation.replace(/\nCOMMIT;\s*$/, "") + body[1] + "\nCOMMIT;\n";
}

if (process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1])) {
  process.stdout.write(process.argv.includes("--finance") ? buildSafeFinanceUpgrade() : buildPaymentUpgrade());
}
