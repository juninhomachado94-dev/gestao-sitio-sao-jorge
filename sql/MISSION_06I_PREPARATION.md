# Mission 06I: local preparation only

Neither adminAuthConfig.enabled nor publicContractConfig.enabled is enabled.
app.js still imports the previous AuthGate. No production installation or publication
was performed. The reservation RPC from Mission 06B is preserved without changes.

## Administrative lifecycle

The prepared gate enables session protection only when explicitly mounted with an
enabled config. A verified administrator unlocks the scope; logout, expiration or
denied verification locks it, aborts pending database/storage HTTP requests, disposes
the layout, removes its navigation/privacy listeners and Realtime subscriptions,
and stops the message scheduler. Contract-template Realtime is closed as well.
Async data reads carry a session generation; older results cannot write the cache
even after another login. Stored data is not removed. Auth listeners remain active
on the login screen to support reauthentication; disposing the entire gate removes
those listeners too.

The guard protects the app interface, not the browser filesystem or developer tools.
Existing unencrypted localStorage can still be inspected by someone with access to
the browser profile. Encryption is outside this mission. Historical list-difference
sync functions remain present and are not executed by tests; their deletion rules
were not changed. Cancellation cannot undo a transaction already committed by the
server: after an uncertain save, reopen and verify the same ID before retrying.

## Public contracts

public_contract_access.sql is an installation draft, never executed against Supabase.
The service uses a separate memory-only anonymous client with only an RPC facade.
With the public flag enabled in isolated tests, the page never calls the legacy
contract store or reads the admin cache. No automatic fallback to table access is
allowed when the public RPC is unavailable.

read_public_contract requires one exact UUID token and returns only display fields,
without internal client/reservation IDs or technical signature evidence.
sign_public_contract accepts only token, PNG signature, content hash, consent and
bounded device metadata. It locks the exact record, generates the signing timestamp
on the server, preserves the original text/owner signature and refuses replacement
of existing signatures. An identical retry acknowledges the previous signature.
The content hash is a stale-content check, not proof of signer identity. The bearer
token grants access to that contract; anyone receiving the link can use it.
Tokens are not logged. No public contract list function is provided.

The SQL intentionally uses SECURITY DEFINER to survive administrative-only table
RLS. Installation must validate the function owner's privileges/RLS behavior,
existing function names, real column types, status vocabulary, triggers, token
entropy and uniqueness, and historical empty-signature representation. The script
refuses to replace existing functions and installs permissions in one transaction.
It does not create table grants or alter policies. Public HTTP rate limiting and
token revocation/expiry require a separately authorized design; links currently
have no expiry. Device metadata is client-supplied, not verified IP evidence.

## Tests and activation order

Tests are outside the repository: mission06i_test.cjs and admin_auth_uid_test.cjs.
They use simulated sessions, mock HTTP and in-memory PostgreSQL/PGlite. No real
login, contract read, signature or database write is performed by these tests.

Before activation:
1. Confirm a recoverable backup and capture schema/policies/grants/function definitions.
2. Validate real metadata and this draft in a separate Supabase staging database.
3. Validate admin sessions, all modules, Realtime, logout and signatures there.
4. With separate authorization, install validated reservation/public RPCs before
   deploying dependent code. Verify owner and EXECUTE privileges.
5. Publish the approved secure gates and test both administrator and public links.
6. Apply separately reviewed admin RLS only after the public RPC path is verified.
   Include contract_templates, checkout tables and Storage in the permissions audit.
7. Test anonymous/other-user denial, admin access, signing and session expiration.

Rollback: preserve an app version compatible with the installed policies; do not
blindly restore local login or anonymous table grants. Revert only the specifically
installed function/policy definitions against the recorded baseline, with explicit
authorization. Never restore a backup over production records just to undo code.
