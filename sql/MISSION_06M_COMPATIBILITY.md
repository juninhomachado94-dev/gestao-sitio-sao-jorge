# Mission 06M: supplied production metadata

Reference: diagnostico_real_supabase_sitio_2026-10-16.json supplied by the administrator.
No production SQL or data access was performed. The source JSON was not modified.

## Confirmed schema and permission facts

- PostgreSQL 17.6; four ordinary tables owned by postgres; RLS enabled, not forced.
- 58 columns, five constraints (four PKs and one UNIQUE token), five valid unique
  indexes, no triggers, no CHECK/FK/domain/enum constraints in this export.
- clients.id UUID; reservations.id/client_id TEXT; all finance IDs/links TEXT;
  generated_contracts.id/client_id/reservation_id/token TEXT.
- Reservation/finance amounts NUMERIC(12,2); dates DATE; times TIME WITHOUT TIME ZONE;
  signed_at TIMESTAMPTZ; signatures TEXT. Extra optional fields have compatible
  null/default behavior and are preserved by the prepared SQL.
- postgres is not superuser, has BYPASSRLS and owns the tables; it has public
  schema CREATE and the required table rights. auth.uid() is UUID/SECURITY INVOKER,
  executable by all four exported roles; anon/authenticated have schema USAGE.
- All four roles have SELECT/INSERT/UPDATE/DELETE/TRUNCATE on the four tables.
  All 16 policies are permissive for PUBLIC with true expressions.
- None of the three new public functions exists in the supplied export.

## Local corrections and result by file

save_reservation_transaction.sql: preflight now expects the real TEXT IDs/links.
Client lookup casts only the supplied link to UUID for comparison with clients.id;
it never converts saved IDs or updates client records. Invalid UUID links or absent
clients fail before writing. Blank reservation IDs are refused. UID authorization,
atomicity, paid-payment preservation, zero-pending preservation and retry IDs remain.
Schema/required effective grants: compatible with the export after these corrections.

public_contract_access.sql: contract ID preflight corrected to TEXT. Read/sign
functions remain exact-token capabilities; only signing fields may be updated.
PK/token UNIQUE, display/evidence columns, timestamp and owner RLS properties match.
Schema/required effective grants: compatible with the export after this correction.

prepare_rpc_bundle.mjs: no code change needed. Combined preflight/creation/ACL changes
remain one transaction. Failure of either part reverts both; records are not changed
by installation. Existing function names/overloads are never replaced.

rollback_prepared_rpcs.sql: no code change needed. Fingerprints include definitions
and ACLs plus owner. Only newly installed functions are removed, RESTRICT/no CASCADE.
Consumers must first move to an approved compatible release. Modified objects abort
rollback. No table, row, signature, policy or historical grant is removed.

## Isolated verification and limits

Tests outside the repository rebuild all 58 columns, nullability/defaults, constraints,
indexes, all 16 policies and effective table/schema privileges from the supplied JSON.
The recreated metadata is compared against the export before test functions/triggers
are added. Extra failure triggers/policies exist only in the test database.

PGlite/PostgreSQL 17.5 was used, not exactly production 17.6. The install role is mapped
to a local NOSUPERUSER/BYPASSRLS owner to reproduce postgres behavior without using the
engine's immutable bootstrap-superuser identity. Harness role memberships/grant options
allow isolated SET ROLE; actual memberships were not exported. auth.uid() simulates
validated JWT claims; real Supabase Auth/PostgREST and multiconnection concurrency are
not reproduced. These distinctions are explicit, not silently treated as equivalence.

Coverage includes admin/other/anon authorization, actual TEXT linkage, legacy non-UUID
reservation ID, client UUID lookup, cents/overflow at NUMERIC(12,2), zero pending edits,
paid rows/IDs unchanged, retries, rollback/failure, UNIQUE token, public signing and
preserved signatures, future restrictive RLS simulation, installation/rollback safety.

Final run: 41 integrated checks passed; generated fixture metadata matched the export
in the 10 compared categories. The repository snapshot was unchanged during tests.
git diff --check and the bundle builder JavaScript syntax check passed.

## Remaining gates before production

1. Confirm recoverable backup and restore test, without overwriting production.
2. Review final creator role, PL/pgSQL USAGE and default function ACLs. These were not
   exported in the original JSON. The administrator later confirmed defaults for
   postgres, anon, authenticated and service_role. The current installer normalizes
   only the new function ACLs before granting the exact allowlist, within its
   transaction; defaults and existing functions remain unchanged. A residual
   unexpected grant still aborts. No production installation was performed here.
3. Recheck metadata close to installation; schema/policies may change after the export.
4. Validate on separate Supabase staging at PostgreSQL 17.6 with real Auth/PostgREST,
   permissions, session expiration and competing writers. No production test writes.
5. Check historical status/token/signature formats using separately authorized methods;
   metadata confirms token uniqueness, not token entropy or all historical values.
6. Keep adminAuthConfig/publicContractConfig disabled in the current app until release
   approval. No published login was changed by this mission.

## Security warning and controlled sequence

RPC installation DOES NOT remove permissive RLS/table grants. Anonymous direct table
reads and writes remain permitted by the exported rules. TRUNCATE is a SQL privilege
outside row-level filtering; no such operation was executed. Plan least-privilege
table/schema/Storage/function permissions separately, without adding permissions here.

After the gates above and explicit approval: record baseline and backup; generate
the bundle locally; install transactionally as the reviewed role; retain fingerprints;
validate existence/ACLs by metadata; publish only approved secure login/public RPC/
reservation code; validate admin and public links; then apply separately approved
permission/RLS hardening and verify denial of direct anon/other-user table access.

Do not publish the reservation form before its RPC exists. Do not close public table
access before the token RPC path works. A rollback must use a compatible secure app
release; never revive local-login fallback or list-difference syncing, never reopen
anonymous grants automatically, never restore backups over current records.

Verdict: compatible with exported schema/required existing grants after local fixes.
NOT yet cleared for unconditional production installation; the gates above remain.
