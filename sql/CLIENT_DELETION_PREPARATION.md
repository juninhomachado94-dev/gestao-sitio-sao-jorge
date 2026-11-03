# Safe client deletion - local preparation only

Prepared 2026-11-03. NOT installed, NOT published, NO production queries or changes.

## Files and scope

- src/js/pages/ClientsPage.js: server inventory before confirmation, counts by
  time/status, explicit joint deletion, busy guard, no optimistic removal.
- src/services/dataService.js: inspectClientDeletion and confirmed deleteClient
  use only delete_client_transaction. Old direct-client DELETE helper removed.
  No list comparison or financial/contract synchronization is called by this flow.
- sql/delete_client_transaction.sql: new transactional capability and scoped ACL.
- sql/diagnose_client_deletion.sql: read-only metadata for a future manual review.
- This document: installation prerequisites, limitations and recovery.

All previous changes, including CalendarPage.js and the reservation/public-contract
RPC preparations, remain in place. No layout/CSS/authentication changes.

## Operation

delete_client_transaction(uuid,text,boolean) validates the administrator UID
2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e inside PostgreSQL. Only authenticated has
API EXECUTE; PUBLIC/anon/service_role and unexpected default grantees are revoked
on this NEW function only. Owner privileges remain; no global grants change.

SECURITY DEFINER requires an audited owner with complete dependency visibility
(BYPASSRLS or equivalent bootstrap privilege). It is a narrowly authorized server
capability, not public writing or a service_role key in the browser. The owner,
role memberships, table privileges and dependency scope MUST be reviewed before
installation. Existing RLS policies are not altered by this preparation.

The preview locks the relevant tables briefly and returns no client personal data:
reservation IDs, count summary, dependency counts and an MD5 concurrency fingerprint
of the client and its complete reservation rows. The hash is NOT authentication.
No rows are changed by preview. Date/status groups overlap: cancelled reservations
may also be future/past; current time uses America/Sao_Paulo on the server.

Confirmation invokes the same capability. It reacquires table locks, validates
the fingerprint and dependencies, then removes ONLY the enumerated reservations
and that client. Exceptions roll back the whole operation, including failures
after the reservation DELETE but before client DELETE. Other clients are untouched.
Unknown dates/status/path formats block deletion rather than being repaired.
Text client UUID links are compared safely without rewriting stored IDs.

Any financial row (received, pending or zero), contract (signed or unsigned),
checklist, occurrence or associated photo blocks joint deletion. Dependencies are
checked by client ID OR reservation ID, including empty/missing client links.
Named financial/contract history with neither identifier conservatively blocks
deletion pending manual attribution; names are never used to delete records.

Checkout-photo matching follows the application's reviewed path prefix. Non-ASCII
or noncanonical reservation path IDs block deletion; unexpected Storage conventions
or further application dependencies require review before release.

Cache entries leave the view only after the exact server response is validated.
Only acknowledged reservation IDs and the target client are removed locally.
Financial and contract caches are not rewritten. The calendar's existing getter
sees the updated reservation cache; its previous orphan-visibility fix is retained.
Malformed local caches are not replaced by an empty list. A local cache failure
after server acknowledgement is explicitly reported as server-confirmed with local
refresh pending; storage must not be cleared blindly or the operation retried blindly.
Existing Realtime continues to refresh other sessions; no new scheduler/channel.

No offline/local-login fallback is allowed for deletion. Missing RPC/session,
incomplete inventory, denial, stale confirmation or ambiguous response produces
an error, not a success. After an uncertain network response, refresh/check online
before retrying. Repeating after confirmed deletion reports client not found,
never assumes a different client or silently treats it as success.

## Compatibility and release blockers

The four main tables were tested using the 58-column metadata supplied on
2026-10-16. CURRENT metadata is not confirmed. Checkout tables and storage.objects
were modeled with fictitious columns for isolated tests, not inspected in production.

Installation refuses an existing function/overload and missing/incompatible required
columns or primary keys. Runtime rejects unknown client/reservation triggers, rules,
inheritance and cascading/unreviewed incoming foreign keys. Missing tables or failed
locks/permissions fail closed. DO NOT grant permissions automatically to bypass this.

Before installing, run/review diagnose_client_deletion.sql manually under an
authorized role. Confirm complete table inventory, custom/non-FK relationships,
checkout/storage schema, privileges for SHARE ROW EXCLUSIVE locks, owner visibility,
function default grants, role memberships and auth.uid semantics. The script does
not install anything or inspect client personal data.

The table locks prevent writes during revalidation/deletion but can delay concurrent
operations. Timeouts are local to the function. The isolated engine is not a real
multi-connection Supabase server: load/concurrency and PostgREST/Auth behavior still
need staging tests before production authorization.

The prepared RPC protects THIS operation, not every legacy writer. Current historical
metadata includes permissive table grants/RLS; direct SQL/API deletes, import/reset
and legacy full-list synchronization remain outside this change. No global integrity
guarantee is claimed until those paths and server enforcement have separately been
reviewed and authorized. Do not execute legacy cleanup functions as a workaround.

## Tests executed (outside Git)

- safe_client_deletion_sql_test.cjs: 26 checks on PGlite/PostgreSQL 17.5 in memory,
  real supplied main-table metadata, SIMULATED Auth and assumed checkout/Storage.
  Admin/other/anon, ACLs/defaults, no reservations, future/past/cancelled/pre-reserved/
  ongoing reservations, paid/pending/zero/direct finance, signed contracts,
  checklists/occurrences/photos/unattributed history, stale snapshot, late dependency,
  noncanonical UUID, mid-operation rollback, retries, triggers, invalid status,
  missing inventory and no replacement of an existing function.
- safe_client_deletion_service_test.cjs: 9 mocked VM checks: preview read-only,
  missing confirmation/session, failure/malformed response, deferred acknowledgement,
  preservation of unrelated/invalid caches and late response after logout.
- safe_client_deletion_ui_test.cjs: 8 Chrome/Playwright checks across 1200px and
  390px: dismiss, dependency block, deferred acknowledgement, error preservation.
- Existing calendar regression: 48 checks passed again; no production requests.
- Separate cancellation proposal: 6 isolated SQL checks passed again.
- JS syntax and git diff --check verified. No package.json/tsconfig.json exists,
  so npm build/TypeScript are not available steps for this static application.

These results are LOCAL, not proof of installed RPCs or corrected production.

## Exact future sequence - requires separate approvals

1. Review read-only metadata and full relationship inventory. Resolve blockers
   without automatically changing schema, RLS or existing data.
2. Confirm a current encrypted backup with a tested recovery of clients/reservations,
   financial rows, contracts and required Auth/Storage coverage. Backup recovery
   is not yet fully confirmed in the preceding backup missions.
3. Test installation, locks, real administrator Auth and PostgREST in an isolated
   Supabase/native PostgreSQL environment with fictitious data. Never copy real
   personal data to shared staging.
4. Obtain explicit approval for installing ONLY the new function and its scoped
   ACL. Execute its single transaction only after all prerequisites are reviewed.
   Installation contains no data deletions; actual confirmed invocation DOES.
5. Verify signature, definition/ACL hashes and owner; record them securely. Preview
   through the real authorized session, with no confirmed deletion or test rows
   in production. The current auth-activation plan still requires approval.
6. Obtain explicit frontend publication approval. Do not publish the entire dirty
   tree blindly: other pending missions have independent installation requirements.
   If RPC is absent, new client deletion fails closed, rather than falling back.
7. Any real deletion requires a separate administrator confirmation of its preview
   and approved backup/operation procedure. No automatic deletion or cascade.

## Recovery and rollback

- Before transaction commit, any exception restores every row automatically.
- After commit, deletion is NOT undone by a code rollback. Recover only explicitly
  reviewed client/reservation rows from a verified pre-operation backup, first in
  isolation. Never overwrite production wholesale or recreate IDs blindly.
- Archive the authorized selection and IDs privately before a real operation,
  together with the function fingerprint and confirmation. No personal archive is
  created by this preparation, and no new audit table is installed implicitly.
- A code rollback must restore only these mission-specific hunks, preserving all
  earlier uncommitted work. Never use reset/checkout to discard the dirty tree.
- Removing the newly installed function and its ACL requires separate approval,
  exact signature/owner/definition verification and RESTRICT (never CASCADE).
  It does not restore deleted data or justify reverting to unsafe direct deletion.

## Separate orphan cancellation

The proposal for reserva-1783439950184 remains OUTSIDE the repository in
orphan_cancellation_PROPOSAL_DO_NOT_EXECUTE.sql. It changes only that reservation's
status after exact ID/date/time/current-status checks and ends with ROLLBACK.
No ID-specific exception, cancellation or financial adjustment was added to this
client-deletion RPC. Any persistent cancellation requires separate authorization.

Release status: PREPARED AND LOCALLY TESTED; NOT READY FOR PRODUCTION EXECUTION
until metadata, backup/recovery, real staging tests and approvals are complete.
