-- Draft only. Fill fingerprints/owner recorded by the approved installation.
-- First switch the app to an approved compatible release; do not break active callers.
-- No tables, rows or RLS changes. Never use CASCADE.
BEGIN;
DO $$
DECLARE item record; function_oid oid;
  expected_owner text := 'EXPECTED_INSTALL_OWNER';
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('public.sign_public_contract(text,text,text,boolean,jsonb)','EXPECTED_SIGN_HASH','EXPECTED_SIGN_ACL_HASH'),
    ('public.read_public_contract(text)','EXPECTED_READ_HASH','EXPECTED_READ_ACL_HASH'),
    ('public.save_reservation_transaction(jsonb,jsonb)','EXPECTED_SAVE_HASH','EXPECTED_SAVE_ACL_HASH')
  ) AS expected(signature,definition_hash,acl_hash) LOOP
    function_oid:=to_regprocedure(item.signature);
    IF function_oid IS NULL THEN CONTINUE; END IF;
    IF item.definition_hash !~ '^[0-9a-f]{32}$' OR item.acl_hash !~ '^[0-9a-f]{32}$'
      OR expected_owner='EXPECTED_INSTALL_OWNER' THEN
      RAISE EXCEPTION 'Record and review installation fingerprints/owner before rollback.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=function_oid
      AND pg_get_userbyid(proowner)=expected_owner
      AND md5(pg_get_functiondef(oid))=item.definition_hash
      AND md5(coalesce(proacl::text,''))=item.acl_hash) THEN
      RAISE EXCEPTION 'Function, ACL changed or owner differs. Rollback aborted without removing anything.';
    END IF;
  END LOOP;
  -- Verify every fingerprint before removing any new function.
  IF to_regprocedure('public.sign_public_contract(text,text,text,boolean,jsonb)') IS NOT NULL THEN
    DROP FUNCTION public.sign_public_contract(text,text,text,boolean,jsonb) RESTRICT;
  END IF;
  IF to_regprocedure('public.read_public_contract(text)') IS NOT NULL THEN
    DROP FUNCTION public.read_public_contract(text) RESTRICT;
  END IF;
  IF to_regprocedure('public.save_reservation_transaction(jsonb,jsonb)') IS NOT NULL THEN
    DROP FUNCTION public.save_reservation_transaction(jsonb,jsonb) RESTRICT;
  END IF;
END $$;
COMMIT;
