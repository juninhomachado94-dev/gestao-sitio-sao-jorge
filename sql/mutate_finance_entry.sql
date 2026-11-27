-- Local preparation only. Requires the reviewed progressive-payment RPC first.
BEGIN;
DO $$ BEGIN
  IF current_user<>'postgres' OR NOT (SELECT rolbypassrls OR rolsuper FROM pg_roles WHERE rolname=current_user) THEN
    RAISE EXCEPTION 'Reviewed postgres owner required.';
  END IF;
  IF to_regclass('public.finance_entry_history') IS NOT NULL OR EXISTS (
    SELECT 1 FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname='mutate_finance_entry'
  ) THEN RAISE EXCEPTION 'Existing financial mutation installation requires review.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.save_reservation_transaction(jsonb,jsonb)')
    AND prosecdef AND proowner=current_user::regrole AND md5(prosrc)='bd518432d417cdef8f08efe17acb5a51'
    AND proconfig=ARRAY['search_path=pg_catalog, public']::text[]) THEN
    RAISE EXCEPTION 'Install the reviewed progressive-payment RPC before restricting direct writes.';
  END IF;
END $$;

CREATE TABLE public.finance_entry_history (
  operation_id uuid PRIMARY KEY,
  entry_id text NOT NULL,
  action text NOT NULL CHECK (action IN ('create','update','delete')),
  request jsonb NOT NULL,
  before_entry jsonb,
  after_entry jsonb,
  actor_uid uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.finance_entry_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.finance_entry_history FROM PUBLIC,anon,authenticated,service_role;
DO $$ DECLARE grantee record; BEGIN
  FOR grantee IN SELECT DISTINCT pg_get_userbyid(a.grantee) name FROM pg_class c
    CROSS JOIN LATERAL aclexplode(c.relacl) a WHERE c.oid='public.finance_entry_history'::regclass
    AND a.grantee<>0 AND a.grantee<>c.relowner LOOP
    EXECUTE format('REVOKE ALL ON public.finance_entry_history FROM %I',grantee.name);
  END LOOP;
END $$;
GRANT SELECT ON public.finance_entry_history TO authenticated;
CREATE POLICY admin_history_read ON public.finance_entry_history FOR SELECT TO authenticated
  USING ((SELECT auth.uid())='2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid);

CREATE FUNCTION public.mutate_finance_entry(
  p_operation_id uuid, p_action text, p_entry jsonb, p_expected jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public AS $$
DECLARE
  desired public.finance_entries%ROWTYPE;
  actual public.finance_entries%ROWTYPE;
  prior public.finance_entry_history%ROWTYPE;
  original jsonb;
  saved jsonb;
  request jsonb:=jsonb_build_object('action',p_action,'entry',p_entry,'expected',p_expected);
  exists_now boolean;
  linked_receipt boolean;
BEGIN
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador autenticado obrigatorio.' USING ERRCODE='42501';
  END IF;
  IF p_operation_id IS NULL OR p_action IS NULL OR p_action NOT IN ('create','update','delete')
    OR jsonb_typeof(p_entry) IS DISTINCT FROM 'object' OR nullif(p_entry->>'id','') IS NULL THEN
    RAISE EXCEPTION 'Operacao financeira invalida.';
  END IF;
  desired:=jsonb_populate_record(NULL::public.finance_entries,p_entry);
  -- Same lock order as reservation payments; no list-difference operations.
  LOCK TABLE public.reservations,public.finance_entries,public.finance_entry_history IN SHARE ROW EXCLUSIVE MODE;
  SELECT * INTO actual FROM public.finance_entries WHERE id=desired.id FOR UPDATE;
  exists_now:=FOUND;
  original:=CASE WHEN exists_now THEN to_jsonb(actual) ELSE NULL END;
  SELECT * INTO prior FROM public.finance_entry_history WHERE operation_id=p_operation_id;
  IF FOUND THEN
    IF prior.request IS DISTINCT FROM request OR prior.actor_uid IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'Tentativa repetida com dados diferentes. Confira a operacao antes de repetir.';
    END IF;
    IF original IS DISTINCT FROM prior.after_entry THEN
      RAISE EXCEPTION 'Operacao anterior concluida, mas o registro mudou depois. Recarregue os dados.';
    END IF;
    RETURN jsonb_build_object('ok',true,'operation_id',p_operation_id,'entry_id',desired.id,
      'action',p_action,'entry',original);
  END IF;
  IF p_action='create' THEN
    IF exists_now OR p_expected IS NOT NULL THEN RAISE EXCEPTION 'Identificador ja existente. Nenhum registro sobrescrito.'; END IF;
  ELSIF NOT exists_now OR p_expected IS NULL OR original IS DISTINCT FROM p_expected THEN
    RAISE EXCEPTION 'Lancamento alterado ou removido por outra sessao. Recarregue antes de editar.';
  END IF;
  linked_receipt:=exists_now AND lower(actual.type) IN ('receita','revenue','entrada') AND (
    nullif(actual.reservation_id,'') IS NOT NULL OR actual.origin='reserva' OR actual.id LIKE 'receita-reserva-%');
  IF p_action='delete' THEN
    IF linked_receipt THEN RAISE EXCEPTION 'Receita vinculada: preserve o historico e registre pagamentos pela reserva.'; END IF;
    DELETE FROM public.finance_entries WHERE id=actual.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Exclusao individual nao confirmada.'; END IF;
  ELSE
    IF desired.type IS NULL OR desired.type NOT IN ('receita','gasto_fixo','gasto_variavel')
      OR desired.amount IS NULL OR desired.amount<0 OR desired.amount::text IN ('NaN','Infinity','-Infinity')
      OR nullif(trim(desired.description),'') IS NULL OR desired.status IS NULL
      OR (desired.type='receita' AND desired.status NOT IN ('recebido','pendente'))
      OR (desired.type<>'receita' AND desired.status NOT IN ('pago','pendente')) THEN
      RAISE EXCEPTION 'Valor, descricao, tipo ou status financeiro invalido.';
    END IF;
    IF p_action='create' THEN
      IF nullif(desired.reservation_id,'') IS NOT NULL OR nullif(desired.client_id,'') IS NOT NULL
        OR desired.origin NOT IN ('manual','conta_fixa','reserva') OR desired.origin IS NULL
        OR (desired.origin='reserva' AND desired.type<>'gasto_variavel')
        OR desired.id LIKE 'receita-reserva-%' THEN
        RAISE EXCEPTION 'Receitas de reservas devem ser criadas pelo salvamento da reserva.';
      END IF;
      INSERT INTO public.finance_entries(id,reservation_id,client_id,client_name,type,origin,description,
        amount,status,payment_method,payment_date,due_date,category,notes)
      VALUES(desired.id,desired.reservation_id,desired.client_id,desired.client_name,desired.type,desired.origin,
        desired.description,desired.amount,desired.status,desired.payment_method,desired.payment_date,
        desired.due_date,desired.category,desired.notes);
    ELSE
      IF desired.id IS DISTINCT FROM actual.id OR desired.type IS DISTINCT FROM actual.type
        OR (desired.origin IS DISTINCT FROM actual.origin AND NOT coalesce((actual.type='gasto_variavel'
          AND nullif(actual.reservation_id,'') IS NULL AND actual.origin IN ('manual','reserva') AND desired.origin IN ('manual','reserva')),false))
        OR desired.client_id IS DISTINCT FROM actual.client_id
        OR desired.reservation_id IS DISTINCT FROM actual.reservation_id THEN
        RAISE EXCEPTION 'Vinculos e tipo do lancamento nao podem ser trocados.';
      END IF;
      IF linked_receipt AND (desired.amount IS DISTINCT FROM actual.amount OR desired.status IS DISTINCT FROM actual.status
        OR desired.client_name IS DISTINCT FROM actual.client_name OR desired.payment_method IS DISTINCT FROM actual.payment_method) THEN
        RAISE EXCEPTION 'Baixe recebimentos pelo formulario da reserva. O historico foi preservado.';
      END IF;
      UPDATE public.finance_entries SET description=desired.description,amount=desired.amount,status=desired.status,origin=desired.origin,
        client_name=desired.client_name,payment_method=desired.payment_method,payment_date=desired.payment_date,
        due_date=desired.due_date,category=desired.category,notes=desired.notes WHERE id=actual.id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Atualizacao individual nao confirmada.'; END IF;
    END IF;
    SELECT to_jsonb(f) INTO saved FROM public.finance_entries f WHERE id=desired.id;
  END IF;
  INSERT INTO public.finance_entry_history(operation_id,entry_id,action,request,before_entry,after_entry,actor_uid)
    VALUES(p_operation_id,desired.id,p_action,request,original,saved,auth.uid());
  RETURN jsonb_build_object('ok',true,'operation_id',p_operation_id,'entry_id',desired.id,'action',p_action,'entry',saved);
END $$;

REVOKE ALL ON FUNCTION public.mutate_finance_entry(uuid,text,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
DO $$ DECLARE grantee record; BEGIN
  FOR grantee IN SELECT DISTINCT pg_get_userbyid(a.grantee) name FROM pg_proc p
    CROSS JOIN LATERAL aclexplode(p.proacl) a WHERE p.oid='public.mutate_finance_entry(uuid,text,jsonb,jsonb)'::regprocedure
    AND a.grantee<>0 AND a.grantee<>p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.mutate_finance_entry(uuid,text,jsonb,jsonb) FROM %I',grantee.name);
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.mutate_finance_entry(uuid,text,jsonb,jsonb) TO authenticated;
-- Existing RLS policies remain unchanged. Old REST list writers lose write access.
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.finance_entries FROM PUBLIC,anon,authenticated;
DO $$ DECLARE api_role text; BEGIN
  FOREACH api_role IN ARRAY ARRAY['anon','authenticated'] LOOP
    IF has_table_privilege(api_role,'public.finance_entries','INSERT')
      OR has_table_privilege(api_role,'public.finance_entries','UPDATE')
      OR has_table_privilege(api_role,'public.finance_entries','DELETE')
      OR has_any_column_privilege(api_role,'public.finance_entries','INSERT')
      OR has_any_column_privilege(api_role,'public.finance_entries','UPDATE') THEN
      RAISE EXCEPTION 'Inherited API write permissions remain. Installation reverted for review.';
    END IF;
  END LOOP;
  IF NOT has_function_privilege('authenticated','public.mutate_finance_entry(uuid,text,jsonb,jsonb)','EXECUTE')
    OR has_function_privilege('anon','public.mutate_finance_entry(uuid,text,jsonb,jsonb)','EXECUTE')
    OR has_function_privilege('service_role','public.mutate_finance_entry(uuid,text,jsonb,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected mutation function permissions. Installation reverted.';
  END IF;
END $$;
COMMIT;
