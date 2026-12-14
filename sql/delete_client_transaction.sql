-- LOCAL PREPARATION ONLY. Requires schema, owner, dependencies and backup review.
-- Never install or invoke in production without separate express authorization.
BEGIN;
DO $$
DECLARE required record; relation oid;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN ('delete_client_transaction','manage_reservation_deletion','_deletion_inventory',
      'delete_generated_contract','clear_unprotected_data')) THEN
    RAISE EXCEPTION 'Existing deletion function must be reviewed; nothing replaced.';
  END IF;
  IF to_regprocedure('auth.uid()') IS NULL OR
    (SELECT prorettype FROM pg_proc WHERE oid=to_regprocedure('auth.uid()'))<>'uuid'::regtype
    THEN RAISE EXCEPTION 'Supabase Auth UUID required.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND (rolbypassrls OR rolsuper)) THEN
    RAISE EXCEPTION 'Reviewed function owner with complete dependency visibility required.';
  END IF;
  FOR required IN SELECT * FROM (VALUES
    ('public.clients','id','uuid'),('public.finance_entries','id','text'),
    ('public.finance_entry_history','entry_id','text'),('public.finance_entry_history','request','jsonb'),
    ('public.finance_entry_history','before_entry','jsonb'),('public.finance_entry_history','after_entry','jsonb'),
    ('public.generated_contracts','id','text'),('public.generated_contracts','status','text'),
    ('public.generated_contracts','signed_at','timestamp with time zone'),
    ('public.generated_contracts','client_signature','text'),
    ('public.reservations','id','text'),('public.reservations','client_id','text'),
    ('public.reservations','start_date','date'),('public.reservations','start_time','time'),
    ('public.reservations','end_date','date'),('public.reservations','end_time','time'),
    ('public.reservations','reservation_status','text'),
    ('public.finance_entries','client_id','text'),('public.finance_entries','reservation_id','text'),
    ('public.finance_entries','client_name','text'),('public.generated_contracts','client_name','text'),
    ('public.generated_contracts','client_id','text'),('public.generated_contracts','reservation_id','text'),
    ('public.clients','name','text'),('public.reservations','client_name','text'),
    ('public.reservations','payment_status','text'),('public.reservations','deposit_value','numeric'),
    ('public.reservations','total_value','numeric'),('public.reservations','remaining_value','numeric')
  ) AS columns_to_review(table_name,column_name,type_name) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid=to_regclass(required.table_name)
      AND a.attname=required.column_name AND a.attnum>0 AND NOT a.attisdropped
      AND (format_type(a.atttypid,NULL)=required.type_name
        OR (required.type_name='time' AND a.atttypid='time'::regtype)
      )) THEN
      RAISE EXCEPTION 'Required column incompatible: %.%',required.table_name,required.column_name;
    END IF;
  END LOOP;
  IF NOT has_table_privilege('public.finance_entry_history','SELECT')
    OR NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid='public.finance_entry_history'::regclass
      AND attname='entry_id' AND attnotnull AND NOT attisdropped) THEN
    RAISE EXCEPTION 'Readable audit history with mandatory entry_id required.';
  END IF;
  FOREACH relation IN ARRAY ARRAY['public.clients'::regclass::oid,'public.reservations'::regclass::oid,
    'public.generated_contracts'::regclass::oid] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid=relation AND contype='p'
      AND conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=relation AND attname='id')]::smallint[]) THEN
      RAISE EXCEPTION 'Single ID primary key required.';
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION public._deletion_inventory(
  p_client_id uuid, p_reservation_id text, p_expected_snapshot text, p_confirm boolean, p_local_history boolean
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $$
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
  rel text;
  linked bigint;
  photos bigint:=0;
  checklists bigint:=0;
  occurrences bigint:=0;
  target public.reservations%ROWTYPE;
  target_name text;
  target_client text;
  action text;
  blocked boolean;
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador autenticado nao autorizado.' USING ERRCODE='42501';
  END IF;
  IF num_nonnulls(p_client_id,p_reservation_id)<>1 OR btrim(p_reservation_id)='' OR p_confirm IS NULL OR p_local_history IS NULL THEN RAISE EXCEPTION 'Pedido invalido.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND (rolbypassrls OR rolsuper)) THEN
    RAISE EXCEPTION 'Complete dependency visibility no longer guaranteed.';
  END IF;
  -- All writers to these tables are excluded during revalidation and deletion.
  LOCK TABLE public.clients,public.reservations,public.finance_entries,
    public.finance_entry_history,public.generated_contracts IN SHARE ROW EXCLUSIVE MODE;
  FOREACH table_id IN ARRAY ARRAY['public.clients'::regclass::oid,'public.reservations'::regclass::oid,
    'public.generated_contracts'::regclass::oid] LOOP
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
       'public.generated_contracts'::regclass,coalesce(to_regclass('public.checkout_checklists'),0),
       coalesce(to_regclass('public.checkout_occurrences'),0)))) THEN
    RAISE EXCEPTION 'Unreviewed foreign dependency or cascade; deletion blocked.';
  END IF;
  -- Optional checkout tables are absent in the four-table export. If present,
  -- require their links and lock them before reading any inventory.
  FOREACH rel IN ARRAY ARRAY['public.checkout_checklists','public.checkout_occurrences','storage.objects'] LOOP
    IF to_regclass(rel) IS NULL THEN CONTINUE; END IF;
    EXECUTE format('LOCK TABLE %s IN SHARE MODE',rel);
    IF rel='storage.objects' THEN
      SELECT count(*) INTO photos FROM storage.objects
        WHERE bucket_id='checkout-photos'
          AND lower(split_part(name,'/',1))=lower(coalesce(p_reservation_id,p_client_id::text));
    ELSE
      EXECUTE format('SELECT count(*) FROM %s
        WHERE ($1 IS NOT NULL AND lower(btrim(reservation_id::text))=lower($1))
           OR ($2 IS NOT NULL AND CASE WHEN pg_input_is_valid(btrim(client_id::text),''uuid'')
               THEN btrim(client_id::text)::uuid=$2 ELSE false END)',rel)
        INTO linked USING p_reservation_id,p_client_id;
      IF rel='public.checkout_checklists' THEN checklists:=linked;
      ELSE occurrences:=linked; END IF;
    END IF;
  END LOOP;

  IF p_reservation_id IS NOT NULL THEN
    SELECT * INTO target FROM ONLY public.reservations WHERE id=p_reservation_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Reserva não encontrada.'; END IF;
    target_name:=target.client_name;
    target_client:=target.client_id;
    reservation_ids:=ARRAY[p_reservation_id];
  ELSE
    SELECT to_jsonb(c) INTO client_record FROM ONLY public.clients c WHERE c.id=p_client_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cliente nao encontrado; nenhum sucesso presumido.'; END IF;
    target_name:=client_record->>'name';
    target_client:=p_client_id::text;
    SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.id),'[]'::jsonb),
      coalesce(array_agg(r.id ORDER BY r.id),ARRAY[]::text[]),count(*),
      count(*) FILTER (WHERE r.start_date IS NULL OR r.end_date IS NULL
        OR r.start_time IS NULL OR r.end_time IS NULL
        OR r.end_date+r.end_time<=r.start_date+r.start_time
        OR r.reservation_status IS NULL
        OR r.reservation_status NOT IN ('Pré-reserva','Reservada','Confirmada','Cancelada')
        OR r.id !~ '^[A-Za-z0-9._-]+$' OR r.id<>btrim(r.id,'-'))
    INTO reservation_records,reservation_ids,total,invalid_records
    FROM ONLY public.reservations r WHERE CASE WHEN pg_input_is_valid(btrim(r.client_id),'uuid')
      THEN btrim(r.client_id)::uuid=p_client_id
      ELSE nullif(lower(btrim(r.client_name)),'')=lower(btrim(target_name)) END;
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
  END IF;

  -- Match explicit reservation links first. Unassigned history is relevant
  -- only for this client or a matching name without a reliable client ID.
  WITH audit AS (
    -- mutate_finance_entry records both versions and the original request.
    -- Retain links even when the current entry no longer exists.
    SELECT h.entry_id, v.entry->>'client_id' AS client_id,
      v.entry->>'client_name' AS client_name, v.entry->>'reservation_id' AS reservation_id
    FROM public.finance_entry_history h
    CROSS JOIN LATERAL (VALUES (h.before_entry),(h.after_entry),
      (h.request->'entry'),(h.request->'expected')) v(entry)
    WHERE jsonb_typeof(v.entry)='object'
  ), history AS (
    SELECT 'finance' AS kind,id,client_id,client_name,reservation_id FROM public.finance_entries
    UNION ALL
    SELECT 'finance',entry_id,client_id,client_name,reservation_id FROM audit
    UNION ALL
    SELECT 'contracts',id,client_id,client_name,reservation_id FROM public.generated_contracts
  ), matches AS (
    SELECT kind,id,lower(btrim(reservation_id))=ANY(ARRAY(SELECT lower(x) FROM unnest(reservation_ids) x)) AS by_reservation,
      CASE WHEN pg_input_is_valid(btrim(client_id),'uuid') AND pg_input_is_valid(btrim(target_client),'uuid')
        THEN btrim(client_id)::uuid=btrim(target_client)::uuid
        ELSE nullif(lower(btrim(client_id)),'')=lower(btrim(target_client)) END AS by_client,
      nullif(btrim(reservation_id),'') IS NULL AS no_reservation,
      (nullif(btrim(client_id),'') IS NULL OR NOT pg_input_is_valid(btrim(client_id),'uuid'))
        AND nullif(lower(btrim(client_name)),'')=lower(btrim(target_name)) AS by_name
    FROM history
  )
  SELECT jsonb_build_object(
    'finance',count(DISTINCT id) FILTER (WHERE kind='finance' AND (by_reservation OR (p_client_id IS NOT NULL AND by_client))),
    'contracts',count(*) FILTER (WHERE kind='contracts' AND (by_reservation OR (p_client_id IS NOT NULL AND by_client))),
    'unresolvedHistory',count(DISTINCT (kind,id)) FILTER (WHERE no_reservation AND (by_name OR (p_reservation_id IS NOT NULL AND by_client))),
    'checklists',checklists,'occurrences',occurrences,'photos',photos,
    'payment',CASE WHEN p_reservation_id IS NOT NULL AND
      (coalesce(target.deposit_value,0)<>0 OR coalesce(target.payment_status,'Pendente')<>'Pendente'
       OR target.remaining_value<target.total_value) THEN 1 ELSE 0 END)
  INTO dependencies FROM matches;

  blocked:=EXISTS (SELECT 1 FROM jsonb_each_text(dependencies) d WHERE d.value::bigint<>0);
  IF p_reservation_id IS NOT NULL THEN
    action:=CASE WHEN blocked OR p_local_history OR p_reservation_id !~ '^[A-Za-z0-9._-]+$'
      OR p_reservation_id<>btrim(p_reservation_id,'-') THEN 'cancel' ELSE 'delete' END;
    snapshot:=md5(jsonb_build_array(to_jsonb(target),dependencies,action,p_local_history)::text);
    IF p_confirm THEN
      IF snapshot IS DISTINCT FROM p_expected_snapshot THEN
        RAISE EXCEPTION 'Reserva ou histórico alterado. Confira novamente.';
      END IF;
      IF action='cancel' THEN
        UPDATE ONLY public.reservations SET reservation_status='Cancelada'
          WHERE id=p_reservation_id AND reservation_status IS DISTINCT FROM 'Cancelada';
      ELSE
        DELETE FROM ONLY public.reservations WHERE id=p_reservation_id;
      END IF;
      GET DIAGNOSTICS affected=ROW_COUNT;
      IF affected<>1 THEN RAISE EXCEPTION 'Reserva não alterada. Confira o estado atual.'; END IF;
    END IF;
    RETURN jsonb_build_object('ok',true,'reservation_id',p_reservation_id,'snapshot',snapshot,
      'already_cancelled',target.reservation_status IS NOT DISTINCT FROM 'Cancelada',
      'dependencies',dependencies,'action',action,'confirmed',p_confirm);
  END IF;

  IF NOT p_confirm THEN
    RETURN jsonb_build_object('ok',true,'deleted',false,'client_id',p_client_id,
      'snapshot',snapshot,'reservation_ids',to_jsonb(reservation_ids),'summary',summary,
      'dependencies',dependencies,'can_delete',total=0 AND NOT blocked);
  END IF;
  IF total<>0 OR blocked OR snapshot IS DISTINCT FROM p_expected_snapshot THEN
    RAISE EXCEPTION 'Cadastro alterado ou com vínculos. Cliente preservado.';
  END IF;
  DELETE FROM ONLY public.clients WHERE id=p_client_id;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF affected<>1 THEN RAISE EXCEPTION 'Cliente não excluído.'; END IF;
  RETURN jsonb_build_object('ok',true,'deleted',true,'client_id',p_client_id,
    'reservation_ids',to_jsonb(reservation_ids),'snapshot',snapshot);
END $$;

CREATE FUNCTION public.delete_client_transaction(
  p_client_id uuid, p_expected_snapshot text DEFAULT NULL, p_confirm boolean DEFAULT false
) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog SET lock_timeout='5s' AS $$
  SELECT public._deletion_inventory(p_client_id,NULL,p_expected_snapshot,p_confirm,false)
$$;

CREATE FUNCTION public.manage_reservation_deletion(
  p_reservation_id text, p_expected_snapshot text DEFAULT NULL, p_confirm boolean DEFAULT false,
  p_local_history boolean DEFAULT false
) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog SET lock_timeout='5s' AS $$
  SELECT public._deletion_inventory(NULL,p_reservation_id,p_expected_snapshot,p_confirm,p_local_history)
$$;

-- Only an authenticated administrator can remove an unsigned generated contract.
CREATE FUNCTION public.delete_generated_contract(p_contract_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog SET lock_timeout='5s' AS $$
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador autenticado obrigatório.' USING ERRCODE='42501';
  END IF;
  DELETE FROM ONLY public.generated_contracts
    WHERE id=p_contract_id AND btrim(p_contract_id)<>''
      AND signed_at IS NULL AND nullif(btrim(client_signature),'') IS NULL
      AND lower(btrim(coalesce(status,''))) NOT IN ('assinado','signed');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contrato assinado ou não encontrado. Exclusão não confirmada.';
  END IF;
  RETURN jsonb_build_object('ok',true,'contract_id',p_contract_id);
END $$;

-- Settings previously issued four independent DELETE requests, including one
-- denied by finance ACLs. Keep the existing explicit reset atomic. Never erase
-- payments or audit rows, and reuse each individual dependency check.
CREATE FUNCTION public.clear_unprotected_data(p_confirm boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog SET lock_timeout='5s' AS $$
DECLARE item record; preview jsonb;
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid OR p_confirm IS NOT TRUE THEN
    RAISE EXCEPTION 'Confirmação administrativa obrigatória.' USING ERRCODE='42501';
  END IF;
  LOCK TABLE public.clients,public.reservations,public.finance_entries,
    public.finance_entry_history,public.generated_contracts IN SHARE ROW EXCLUSIVE MODE;
  IF EXISTS (SELECT FROM public.finance_entries) THEN
    RAISE EXCEPTION 'Limpeza bloqueada por lançamentos financeiros. Nenhum dado foi apagado.';
  END IF;
  FOR item IN SELECT id FROM public.reservations LOOP
    preview:=public._deletion_inventory(NULL,item.id,NULL,false,false);
    IF preview->>'action' IS DISTINCT FROM 'delete' THEN
      RAISE EXCEPTION 'Limpeza bloqueada por histórico de reserva. Nenhum dado foi apagado.';
    END IF;
    PERFORM public._deletion_inventory(NULL,item.id,preview->>'snapshot',true,false);
  END LOOP;
  FOR item IN SELECT id FROM public.clients LOOP
    preview:=public._deletion_inventory(item.id,NULL,NULL,false,false);
    PERFORM public._deletion_inventory(item.id,NULL,preview->>'snapshot',true,false);
  END LOOP;
  FOR item IN SELECT id FROM public.generated_contracts LOOP
    PERFORM public.delete_generated_contract(item.id);
  END LOOP;
  RETURN jsonb_build_object('ok',true,'cleared',true);
END $$;

-- Remove default grants including Supabase role defaults. Only the wrappers
-- are callable by authenticated users. The shared function runs as invoker.
DO $$ DECLARE fn regprocedure; inherited record;
BEGIN
  FOREACH fn IN ARRAY ARRAY[
    'public.delete_generated_contract(text)'::regprocedure,
    'public.clear_unprotected_data(boolean)'::regprocedure,
    'public._deletion_inventory(uuid,text,text,boolean,boolean)'::regprocedure,
    'public.delete_client_transaction(uuid,text,boolean)'::regprocedure,
    'public.manage_reservation_deletion(text,text,boolean,boolean)'::regprocedure
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC',fn);
    FOR inherited IN SELECT pg_get_userbyid(a.grantee) AS name
      FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
      WHERE p.oid=fn AND a.grantee<>0 AND a.grantee<>p.proowner
    LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I',fn,inherited.name);
    END LOOP;
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.delete_client_transaction(uuid,text,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.manage_reservation_deletion(text,text,boolean,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_generated_contract(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.clear_unprotected_data(boolean) TO authenticated;

-- Existing permissive policies may also serve non-delete operations.
-- Restrictive DELETE policies still deny direct access after an accidental regrant.
REVOKE DELETE, TRUNCATE ON public.clients,public.reservations,public.generated_contracts
  FROM PUBLIC,anon,authenticated;
DO $$
DECLARE tbl regclass; api_role text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['public.clients'::regclass,'public.reservations'::regclass,
                              'public.generated_contracts'::regclass] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid=tbl) THEN
      RAISE EXCEPTION 'RLS must already be enabled on %',tbl;
    END IF;
    EXECUTE format('CREATE POLICY deny_direct_app_delete ON %s AS RESTRICTIVE
                    FOR DELETE TO anon, authenticated USING (false)',tbl);
    FOREACH api_role IN ARRAY ARRAY['anon','authenticated'] LOOP
      IF has_table_privilege(api_role,tbl,'DELETE,TRUNCATE') THEN
        RAISE EXCEPTION 'Unexpected inherited delete or truncate privilege: %, %',api_role,tbl;
      END IF;
    END LOOP;
  END LOOP;
END $$;
COMMIT;
