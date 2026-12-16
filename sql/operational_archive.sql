-- Incremental migration after delete_client_transaction.sql. No backfill.
BEGIN;
SET LOCAL lock_timeout='5s';
ALTER TABLE public.clients ADD COLUMN archived_at timestamptz;
ALTER TABLE public.reservations ADD COLUMN archived_at timestamptz;

-- Block stale edits, direct archive writes and recreation of active links.
CREATE FUNCTION public.guard_operational_archive() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $$
BEGIN
  IF TG_OP <> 'INSERT' AND OLD.archived_at IS NOT NULL THEN
    RAISE EXCEPTION 'Registro arquivado. Atualize a lista.';
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  IF NEW.archived_at IS NOT NULL AND
    (TG_OP='INSERT' OR current_user <> pg_get_userbyid((SELECT relowner FROM pg_class WHERE oid=TG_RELID))) THEN
    RAISE EXCEPTION 'Arquivamento requer autorização.' USING ERRCODE='42501';
  END IF;
  IF TG_TABLE_NAME='reservations' THEN
    IF NEW.archived_at IS NOT NULL THEN
      NEW.reservation_status:='Cancelada';
    ELSIF TG_OP='INSERT' OR NEW.client_id IS DISTINCT FROM OLD.client_id THEN
      PERFORM 1 FROM public.clients WHERE id=btrim(NEW.client_id)::uuid AND archived_at IS NULL FOR SHARE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Selecione um cliente ativo.'; END IF;
    END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_operational_archive() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_operational_archive BEFORE INSERT OR UPDATE OR DELETE ON public.clients
  FOR EACH ROW EXECUTE FUNCTION public.guard_operational_archive();
CREATE TRIGGER guard_operational_archive BEFORE INSERT OR UPDATE OR DELETE ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_operational_archive();

-- Keep the installed inventory and its ACL. Exempt only our reviewed trigger.
DO $$
DECLARE
  inventory regprocedure:='public._deletion_inventory(uuid,text,text,boolean,boolean)'::regprocedure;
  original text:=pg_get_functiondef(inventory);
  needle text:='tgrelid=table_id AND NOT tgisinternal';
BEGIN
  IF position(needle in original)=0 OR EXISTS (
    SELECT FROM pg_class WHERE oid IN ('public.clients'::regclass,'public.reservations'::regclass)
      AND pg_get_userbyid(relowner)<>current_user
  ) OR NOT EXISTS (SELECT FROM pg_roles WHERE rolname=current_user AND (rolbypassrls OR rolsuper))
    THEN RAISE EXCEPTION 'Confira o inventário e o proprietário antes de instalar.'; END IF;
  EXECUTE replace(original,needle,needle||$guard$
        AND NOT (tgname='guard_operational_archive'
          AND tgfoid='public.guard_operational_archive()'::regprocedure
          AND tgrelid IN ('public.clients'::regclass,'public.reservations'::regclass))$guard$);
END $$;

CREATE FUNCTION public.remove_operational_record(
  p_kind text, p_id text, p_local_history boolean, p_expected_snapshot text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog SET lock_timeout='5s' AS $$
DECLARE
  cid uuid;
  rid text;
  review jsonb;
  linked text[]:='{}';
  action text;
  fingerprint text;
  stamp timestamptz;
  affected integer;
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador autenticado obrigatório.' USING ERRCODE='42501';
  END IF;
  IF p_kind='client' THEN cid:=p_id::uuid;
  ELSIF p_kind='reservation' THEN rid:=p_id;
  ELSE RAISE EXCEPTION 'Tipo inválido.'; END IF;

  -- Inventory locks all writers through the end of this transaction.
  review:=public._deletion_inventory(cid,rid,NULL,false,p_local_history);
  IF cid IS NOT NULL THEN
    IF EXISTS (SELECT FROM public.clients WHERE id=cid AND archived_at IS NOT NULL)
      THEN RAISE EXCEPTION 'Cliente já arquivado.'; END IF;
    -- Only explicit UUID links can authorize a cascade. Names never suffice.
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO linked FROM public.reservations
      WHERE archived_at IS NULL AND CASE WHEN pg_input_is_valid(btrim(client_id),'uuid')
        THEN btrim(client_id)::uuid=cid ELSE false END;
    action:=CASE WHEN (review->>'can_delete')::boolean AND NOT p_local_history
      AND cardinality(linked)=0 THEN 'delete' ELSE 'archive' END;
  ELSE
    IF EXISTS (SELECT FROM public.reservations WHERE id=rid AND archived_at IS NOT NULL)
      THEN RAISE EXCEPTION 'Reserva já arquivada.'; END IF;
    linked:=ARRAY[rid];
    action:=CASE WHEN review->>'action'='delete' THEN 'delete' ELSE 'archive' END;
  END IF;
  fingerprint:=md5(jsonb_build_array(p_kind,p_id,review->>'snapshot',linked,action,p_local_history)::text);
  IF p_expected_snapshot IS NOT NULL THEN
    IF fingerprint<>p_expected_snapshot THEN RAISE EXCEPTION 'Dados alterados. Confira novamente.'; END IF;
    IF action='delete' THEN
      PERFORM public._deletion_inventory(cid,rid,review->>'snapshot',true,p_local_history);
    ELSE
      stamp:=statement_timestamp();
      UPDATE public.reservations SET archived_at=stamp,reservation_status='Cancelada'
        WHERE id=ANY(linked) AND archived_at IS NULL;
      GET DIAGNOSTICS affected=ROW_COUNT;
      IF affected<>cardinality(linked) THEN RAISE EXCEPTION 'Vínculos alterados.'; END IF;
      IF cid IS NOT NULL THEN
        UPDATE public.clients SET archived_at=stamp WHERE id=cid AND archived_at IS NULL;
        IF NOT FOUND THEN RAISE EXCEPTION 'Cliente alterado.'; END IF;
      END IF;
    END IF;
  END IF;
  RETURN jsonb_build_object('ok',true,'kind',p_kind,'id',p_id,'action',action,
    'reservation_ids',linked,'snapshot',fingerprint,'confirmed',p_expected_snapshot IS NOT NULL,
    'archived_at',stamp);
END $$;
REVOKE ALL ON FUNCTION public.remove_operational_record(text,text,boolean,text) FROM PUBLIC,anon;
DO $$ DECLARE role_name text;
BEGIN
  FOR role_name IN SELECT pg_get_userbyid(a.grantee) FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(p.proacl) a
    WHERE p.oid='public.remove_operational_record(text,text,boolean,text)'::regprocedure
      AND a.grantee<>0 AND a.grantee<>p.proowner
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.remove_operational_record(text,text,boolean,text) FROM %I',role_name);
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.remove_operational_record(text,text,boolean,text) TO authenticated;
COMMIT;
