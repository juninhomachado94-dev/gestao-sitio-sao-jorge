-- LOCAL PREPARATION ONLY. Requires schema, owner, dependencies and backup review.
-- Never install or invoke in production without separate express authorization.
BEGIN;
DO $$
DECLARE required record; relation oid;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname='delete_client_transaction') THEN
    RAISE EXCEPTION 'Existing deletion function must be reviewed; nothing replaced.';
  END IF;
  IF to_regprocedure('auth.uid()') IS NULL OR
    (SELECT prorettype FROM pg_proc WHERE oid=to_regprocedure('auth.uid()'))<>'uuid'::regtype
    THEN RAISE EXCEPTION 'Supabase Auth UUID required.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND (rolbypassrls OR rolsuper)) THEN
    RAISE EXCEPTION 'Reviewed function owner with complete dependency visibility required.';
  END IF;
  IF to_regclass('public.checkout_checklists') IS NULL OR to_regclass('public.checkout_occurrences') IS NULL
    OR to_regclass('storage.objects') IS NULL THEN
    RAISE EXCEPTION 'Checkout and Storage inventory missing. Installation blocked.';
  END IF;
  FOR required IN SELECT * FROM (VALUES
    ('public.clients','id','uuid'),
    ('public.reservations','id','text'),('public.reservations','client_id','text'),
    ('public.reservations','start_date','date'),('public.reservations','start_time','time'),
    ('public.reservations','end_date','date'),('public.reservations','end_time','time'),
    ('public.reservations','reservation_status','text'),
    ('public.finance_entries','client_id','text'),('public.finance_entries','reservation_id','text'),
    ('public.finance_entries','client_name','text'),('public.generated_contracts','client_name','text'),
    ('public.generated_contracts','client_id','text'),('public.generated_contracts','reservation_id','text'),
    ('public.checkout_checklists','client_id','link'),('public.checkout_checklists','reservation_id','link'),
    ('public.checkout_occurrences','client_id','link'),('public.checkout_occurrences','reservation_id','link'),
    ('storage.objects','bucket_id','text'),('storage.objects','name','text')
  ) AS columns_to_review(table_name,column_name,type_name) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid=to_regclass(required.table_name)
      AND a.attname=required.column_name AND a.attnum>0 AND NOT a.attisdropped
      AND (format_type(a.atttypid,NULL)=required.type_name
        OR (required.type_name='time' AND a.atttypid='time'::regtype)
        OR (required.type_name='link' AND a.atttypid IN ('uuid'::regtype,'text'::regtype)))) THEN
      RAISE EXCEPTION 'Required column incompatible: %.%',required.table_name,required.column_name;
    END IF;
  END LOOP;
  FOREACH relation IN ARRAY ARRAY['public.clients'::regclass::oid,'public.reservations'::regclass::oid] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid=relation AND contype='p'
      AND conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=relation AND attname='id')]::smallint[]) THEN
      RAISE EXCEPTION 'Single ID primary key required.';
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION public.delete_client_transaction(
  p_client_id uuid, p_expected_snapshot text DEFAULT NULL, p_confirm boolean DEFAULT false
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog SET lock_timeout='5s' SET statement_timeout='15s' AS $$
DECLARE
  client_record jsonb;
  reservation_records jsonb;
  reservation_ids text[];
  snapshot text;
  dependencies jsonb;
  summary jsonb;
  total integer;
  invalid_records integer;
  affected integer;
  table_id oid;
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador autenticado nao autorizado.' USING ERRCODE='42501';
  END IF;
  IF p_client_id IS NULL OR p_confirm IS NULL THEN RAISE EXCEPTION 'Pedido invalido.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND (rolbypassrls OR rolsuper)) THEN
    RAISE EXCEPTION 'Complete dependency visibility no longer guaranteed.';
  END IF;
  -- All writers to these tables are excluded during revalidation and deletion.
  LOCK TABLE public.clients,public.reservations,public.finance_entries,
    public.generated_contracts,public.checkout_checklists,public.checkout_occurrences,
    storage.objects IN SHARE ROW EXCLUSIVE MODE;
  FOREACH table_id IN ARRAY ARRAY['public.clients'::regclass::oid,'public.reservations'::regclass::oid] LOOP
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid=table_id AND NOT tgisinternal)
      OR EXISTS (SELECT 1 FROM pg_rewrite WHERE ev_class=table_id AND rulename<>'_RETURN')
      OR EXISTS (SELECT 1 FROM pg_inherits WHERE inhparent=table_id OR inhrelid=table_id)
      OR (SELECT relkind FROM pg_class WHERE oid=table_id)<>'r' THEN
      RAISE EXCEPTION 'Triggers, rules or inherited tables need review; deletion blocked.';
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_constraint WHERE contype='f'
    AND confrelid IN ('public.clients'::regclass,'public.reservations'::regclass)
    AND (confdeltype NOT IN ('a','r') OR conrelid NOT IN
      ('public.reservations'::regclass,'public.finance_entries'::regclass,
       'public.generated_contracts'::regclass,'public.checkout_checklists'::regclass,
       'public.checkout_occurrences'::regclass))) THEN
    RAISE EXCEPTION 'Unreviewed foreign dependency or cascade; deletion blocked.';
  END IF;
  SELECT to_jsonb(c) INTO client_record FROM ONLY public.clients c WHERE c.id=p_client_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cliente nao encontrado; nenhum sucesso presumido.'; END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.id),'[]'::jsonb),
    coalesce(array_agg(r.id ORDER BY r.id),ARRAY[]::text[]),count(*),
    count(*) FILTER (WHERE r.start_date IS NULL OR r.end_date IS NULL
      OR r.start_time IS NULL OR r.end_time IS NULL
      OR r.end_date+r.end_time<=r.start_date+r.start_time
      OR r.reservation_status IS NULL
      OR r.reservation_status NOT IN ('Pré-reserva','Reservada','Confirmada','Cancelada')
      OR r.id !~ '^[A-Za-z0-9._-]+$' OR r.id<>btrim(r.id,'-'))
  INTO reservation_records,reservation_ids,total,invalid_records
  FROM ONLY public.reservations r WHERE CASE WHEN pg_input_is_valid(r.client_id,'uuid')
    THEN r.client_id::uuid=p_client_id ELSE false END;
  snapshot:=md5(jsonb_build_object('client',client_record,'reservations',reservation_records)::text);
  SELECT jsonb_build_object(
    'total',total,
    'future',count(*) FILTER (WHERE r.start_date+r.start_time>timezone('America/Sao_Paulo',statement_timestamp())),
    'ongoing',count(*) FILTER (WHERE r.start_date+r.start_time<=timezone('America/Sao_Paulo',statement_timestamp())
      AND r.end_date+r.end_time>=timezone('America/Sao_Paulo',statement_timestamp())),
    'past',count(*) FILTER (WHERE r.end_date+r.end_time<timezone('America/Sao_Paulo',statement_timestamp())),
    'confirmed',count(*) FILTER (WHERE r.reservation_status='Confirmada'),
    'cancelled',count(*) FILTER (WHERE r.reservation_status='Cancelada'),
    'preReserved',count(*) FILTER (WHERE r.reservation_status='Pré-reserva'),
    'reserved',count(*) FILTER (WHERE r.reservation_status='Reservada'),
    'invalid',invalid_records) INTO summary
  FROM ONLY public.reservations r WHERE r.id=ANY(reservation_ids);
  SELECT jsonb_build_object(
    'finance',(SELECT count(*) FROM public.finance_entries f
      WHERE (CASE WHEN pg_input_is_valid(f.client_id::text,'uuid') THEN f.client_id::text::uuid=p_client_id ELSE false END)
        OR btrim(f.reservation_id)=ANY(reservation_ids)),
    'contracts',(SELECT count(*) FROM public.generated_contracts g
      WHERE (CASE WHEN pg_input_is_valid(g.client_id::text,'uuid') THEN g.client_id::text::uuid=p_client_id ELSE false END)
        OR btrim(g.reservation_id)=ANY(reservation_ids)),
    'checklists',(SELECT count(*) FROM public.checkout_checklists k
      WHERE (CASE WHEN pg_input_is_valid(k.client_id::text,'uuid') THEN k.client_id::text::uuid=p_client_id ELSE false END)
        OR btrim(k.reservation_id::text)=ANY(reservation_ids)),
    'occurrences',(SELECT count(*) FROM public.checkout_occurrences o
      WHERE (CASE WHEN pg_input_is_valid(o.client_id::text,'uuid') THEN o.client_id::text::uuid=p_client_id ELSE false END)
        OR btrim(o.reservation_id::text)=ANY(reservation_ids)),
    'photos',(SELECT count(*) FROM storage.objects s WHERE s.bucket_id='checkout-photos'
      AND (lower(split_part(s.name,'/',1))=ANY(ARRAY(SELECT lower(x) FROM unnest(reservation_ids) x))
        OR lower(split_part(s.name,'/',1))=p_client_id::text)),
    -- Unattributed named history cannot safely be assigned by a potentially shared name.
    'unresolvedHistory',
      (SELECT count(*) FROM public.finance_entries f WHERE nullif(btrim(f.client_id::text),'') IS NULL
        AND nullif(btrim(f.reservation_id),'') IS NULL AND nullif(btrim(f.client_name),'') IS NOT NULL)
      +(SELECT count(*) FROM public.generated_contracts g WHERE nullif(btrim(g.client_id::text),'') IS NULL
        AND nullif(btrim(g.reservation_id),'') IS NULL AND nullif(btrim(g.client_name),'') IS NOT NULL)) INTO dependencies;
  IF NOT p_confirm THEN
    RETURN jsonb_build_object('ok',true,'deleted',false,'client_id',p_client_id,
      'snapshot',snapshot,'reservation_ids',to_jsonb(reservation_ids),'summary',summary,
      'dependencies',dependencies,'can_delete',invalid_records=0 AND NOT EXISTS
        (SELECT 1 FROM jsonb_each_text(dependencies) d WHERE d.value::bigint<>0));
  END IF;
  IF p_expected_snapshot IS NULL OR p_expected_snapshot IS DISTINCT FROM snapshot THEN
    RAISE EXCEPTION 'Cadastro ou reservas mudaram. Confira novamente antes de excluir.';
  END IF;
  IF invalid_records<>0 OR EXISTS (SELECT 1 FROM jsonb_each_text(dependencies) d WHERE d.value::bigint<>0) THEN
    RAISE EXCEPTION 'Historico ou dependencias existentes. Exclusao bloqueada; registros preservados.';
  END IF;
  DELETE FROM ONLY public.reservations r
  WHERE r.id=ANY(reservation_ids) AND CASE WHEN pg_input_is_valid(r.client_id,'uuid')
    THEN r.client_id::uuid=p_client_id ELSE false END;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF affected<>total THEN RAISE EXCEPTION 'Quantidade inesperada de reservas; rollback.'; END IF;
  DELETE FROM ONLY public.clients c WHERE c.id=p_client_id;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF affected<>1 THEN RAISE EXCEPTION 'Cliente nao excluido; rollback integral.'; END IF;
  RETURN jsonb_build_object('ok',true,'deleted',true,'client_id',p_client_id,
    'reservation_ids',to_jsonb(reservation_ids),'snapshot',snapshot);
END $$;

REVOKE ALL ON FUNCTION public.delete_client_transaction(uuid,text,boolean) FROM PUBLIC;
DO $$ DECLARE inherited record;
BEGIN
  FOR inherited IN SELECT pg_get_userbyid(a.grantee) AS name
    FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
    WHERE p.oid='public.delete_client_transaction(uuid,text,boolean)'::regprocedure
      AND a.grantee<>0 AND a.grantee<>p.proowner
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.delete_client_transaction(uuid,text,boolean) FROM %I',inherited.name);
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.delete_client_transaction(uuid,text,boolean) TO authenticated;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
    WHERE p.oid='public.delete_client_transaction(uuid,text,boolean)'::regprocedure
      AND a.grantee<>p.proowner AND (a.grantee<>(SELECT oid FROM pg_roles WHERE rolname='authenticated')
        OR a.is_grantable)) THEN
    RAISE EXCEPTION 'Unexpected capability grant; installation rolled back.';
  END IF;
END $$;
COMMIT;
