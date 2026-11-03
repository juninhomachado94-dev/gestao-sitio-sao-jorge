import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { resolve } from "node:path";

// Builds SQL locally only. No database connection, execution or file modification.
export function buildInstallSQL() {
  const bodies = ["save_reservation_transaction.sql", "public_contract_access.sql"].map((name) => {
    const source = readFileSync(new URL(name, import.meta.url), "utf8").replace(/^\uFEFF/, "");
    const start = source.indexOf("\nBEGIN;");
    const end = source.lastIndexOf("\nCOMMIT;");
    if (start < 0 || end <= start || source.slice(end + 8).trim()) {
      throw new Error(`Unexpected installation wrapper: ${name}`);
    }
    return source.slice(start + 7, end);
  });
  return `-- Prepared bundle only; separate production authorization is mandatory.\nBEGIN;\n${bodies.join("\n")}\n
SELECT proname, pg_get_userbyid(proowner) AS owner,
  md5(pg_get_functiondef(oid)) AS installed_definition_hash,
  md5(coalesce(proacl::text,'')) AS installed_acl_hash, proacl
FROM pg_proc WHERE pronamespace='public'::regnamespace
  AND proname IN ('save_reservation_transaction','read_public_contract','sign_public_contract')
ORDER BY proname;
COMMIT;\n`;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.stdout.write(buildInstallSQL());
}
