-- LOCAL PREPARATION ONLY. Review schema, ownership, RLS and tokens before installation.
-- A privileged owner is required; callers receive only the two bounded capabilities.
-- No table grants, table changes, historical cleanup or RLS changes here.
BEGIN;
DO $$
DECLARE item record; actual_type oid; table_owner oid; forced boolean;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN ('read_public_contract','sign_public_contract')) THEN
    RAISE EXCEPTION 'Existing function found. Inspect it before installing; nothing replaced.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated')
    OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN
    RAISE EXCEPTION 'Required Supabase roles are absent.';
  END IF;
  FOR item IN SELECT * FROM (VALUES
    ('id','text'),('token','text'),('client_name','text'),('contract_text','text'),
    ('owner_signature','text'),('client_signature','text'),('signed_at','timestamptz'),
    ('status','text'),('signature_token','text'),('signer_user_agent','text'),
    ('signer_timezone','text'),('signer_language','text'),('signer_platform','text')
  ) AS required(column_name,type_name) LOOP
    SELECT a.atttypid INTO actual_type FROM pg_attribute a
      WHERE a.attrelid=to_regclass('public.generated_contracts') AND a.attname=item.column_name
        AND a.attnum>0 AND NOT a.attisdropped;
    IF NOT FOUND OR (actual_type<>item.type_name::regtype AND NOT
      (item.type_name='text' AND actual_type='varchar'::regtype)
      AND NOT (item.column_name='owner_signature' AND actual_type IN ('json'::regtype,'jsonb'::regtype))) THEN
      RAISE EXCEPTION 'Missing/incompatible contract column %. Confirm metadata first.',item.column_name;
    END IF;
  END LOOP;
  SELECT relowner,relforcerowsecurity INTO table_owner,forced FROM pg_class WHERE oid='public.generated_contracts'::regclass;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND
    (rolsuper OR rolbypassrls OR (oid=table_owner AND NOT forced))) THEN
    RAISE EXCEPTION 'Reviewed RLS-capable function owner is required. Do not broaden table access.';
  END IF;
  IF NOT has_table_privilege(current_user,'public.generated_contracts','SELECT')
    OR NOT has_table_privilege(current_user,'public.generated_contracts','UPDATE') THEN
    RAISE EXCEPTION 'Function owner lacks required contract privileges.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.generated_contracts'::regclass AND contype='p'
    AND conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid='public.generated_contracts'::regclass AND attname='id')]::smallint[]) THEN
    RAISE EXCEPTION 'Single-column primary key on contract ID is required.';
  END IF;
END $$;

CREATE FUNCTION public.read_public_contract(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE c public.generated_contracts%ROWTYPE;
BEGIN
  IF p_token IS NULL OR p_token !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN RETURN NULL; END IF;
  BEGIN
    SELECT * INTO STRICT c FROM public.generated_contracts WHERE token=p_token;
  EXCEPTION WHEN no_data_found OR too_many_rows THEN RETURN NULL;
  END;
  IF c.status IS NULL OR c.status NOT IN ('gerado','enviado','assinado') THEN RETURN NULL; END IF;
  RETURN jsonb_build_object('client_name',c.client_name,'contract_text',c.contract_text,
    'owner_signature',c.owner_signature,'client_signature',c.client_signature,
    'signed_at',c.signed_at,'status',c.status,'content_hash',md5(c.contract_text));
END $$;

CREATE FUNCTION public.sign_public_contract(
  p_token text, p_signature text, p_content_hash text, p_accepted boolean, p_evidence jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE c public.generated_contracts%ROWTYPE; image_bytes bytea;
BEGIN
  IF p_token IS NULL OR p_token !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    OR p_accepted IS DISTINCT FROM true OR p_signature IS NULL OR length(p_signature)>1500000
    OR p_signature !~ '^data:image/png;base64,[A-Za-z0-9+/]+={0,2}$'
    OR p_content_hash IS NULL OR p_evidence IS NULL OR jsonb_typeof(p_evidence)<>'object'
    OR length(p_evidence::text)>4096 THEN RAISE EXCEPTION 'Invalid signing request.'; END IF;
  image_bytes:=decode(substr(p_signature,23),'base64');
  IF octet_length(image_bytes)<8 OR encode(substring(image_bytes from 1 for 8),'hex')<>'89504e470d0a1a0a' THEN
    RAISE EXCEPTION 'Invalid signature image.';
  END IF;
  BEGIN
    SELECT * INTO STRICT c FROM public.generated_contracts WHERE token=p_token FOR UPDATE;
  EXCEPTION WHEN no_data_found OR too_many_rows THEN RAISE EXCEPTION 'Contract unavailable.';
  END;
  IF c.contract_text IS NULL OR md5(c.contract_text) IS DISTINCT FROM p_content_hash THEN
    RAISE EXCEPTION 'Contract changed. Read it again before signing.';
  END IF;
  -- Retries may acknowledge the exact same signature, never replace an existing one.
  IF c.client_signature IS NOT NULL AND c.client_signature<>'' THEN
    IF c.status='assinado' AND c.client_signature=p_signature THEN
      RETURN public.read_public_contract(p_token);
    END IF;
    RAISE EXCEPTION 'Contract already signed; signature preserved.';
  END IF;
  IF c.signed_at IS NOT NULL OR c.status IS NULL OR c.status NOT IN ('gerado','enviado') THEN
    RAISE EXCEPTION 'Contract is not available for signing.';
  END IF;
  UPDATE public.generated_contracts SET client_signature=p_signature,signed_at=clock_timestamp(),
    status='assinado',signature_token=p_token,
    signer_user_agent=left(coalesce(p_evidence->>'user_agent',''),512),
    signer_timezone=left(coalesce(p_evidence->>'timezone',''),128),
    signer_language=left(coalesce(p_evidence->>'language',''),64),
    signer_platform=left(coalesce(p_evidence->>'platform',''),128)
  WHERE id=c.id;
  RETURN public.read_public_contract(p_token);
END $$;

REVOKE ALL ON FUNCTION public.read_public_contract(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sign_public_contract(text,text,text,boolean,jsonb) FROM PUBLIC;
-- Normalize only the two new capabilities, never schema-wide/default privileges.
DO $$ DECLARE inherited_role record;
BEGIN
  FOR inherited_role IN
    SELECT DISTINCT target.signature,pg_get_userbyid(acl.grantee) AS role_name
    FROM (VALUES ('public.read_public_contract(text)'),
      ('public.sign_public_contract(text,text,text,boolean,jsonb)')) AS target(signature)
    JOIN pg_proc p ON p.oid=to_regprocedure(target.signature)
    CROSS JOIN LATERAL aclexplode(p.proacl) acl
    WHERE acl.grantee<>0 AND acl.grantee<>p.proowner
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I',inherited_role.signature,inherited_role.role_name);
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.read_public_contract(text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sign_public_contract(text,text,text,boolean,jsonb) TO anon,authenticated;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
    WHERE p.oid IN ('public.read_public_contract(text)'::regprocedure,
      'public.sign_public_contract(text,text,text,boolean,jsonb)'::regprocedure)
      AND acl.privilege_type='EXECUTE' AND acl.grantee NOT IN
        (p.proowner,(SELECT oid FROM pg_roles WHERE rolname='anon'),
          (SELECT oid FROM pg_roles WHERE rolname='authenticated'))) THEN
    RAISE EXCEPTION 'Unexpected default function grant. Installation reverted; review ACL.';
  END IF;
END $$;
COMMIT;
