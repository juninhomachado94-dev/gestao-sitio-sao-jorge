-- Preparacao local. NAO aplicar em producao sem revisao e autorizacao.
BEGIN;
DO $$
DECLARE item record; actual_type oid; max_length integer;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname='save_reservation_transaction') THEN
    RAISE EXCEPTION 'Existing reservation function found. Inspect definition and ACL before installation.';
  END IF;
  IF to_regprocedure('auth.uid()') IS NULL OR
    (SELECT prorettype FROM pg_proc WHERE oid=to_regprocedure('auth.uid()'))<>'uuid'::regtype THEN
    RAISE EXCEPTION 'auth.uid() returning UUID is required.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated')
    OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN
    RAISE EXCEPTION 'Required Supabase roles are absent.';
  END IF;
  FOR item IN SELECT * FROM (VALUES
    ('clients','id','uuid'),
    ('reservations','id','text'),('reservations','client_id','text'),
    ('reservations','client_name','text'),('reservations','start_date','date'),('reservations','end_date','date'),
    ('reservations','start_time','time'),('reservations','end_time','time'),
    ('reservations','event_type','text'),('reservations','total_value','numeric'),
    ('reservations','deposit_value','numeric'),('reservations','remaining_value','numeric'),
    ('reservations','payment_method','text'),('reservations','payment_status','text'),
    ('reservations','reservation_status','text'),('reservations','notes','text'),
    ('finance_entries','id','text'),('finance_entries','reservation_id','text'),
    ('finance_entries','client_id','text'),('finance_entries','client_name','text'),
    ('finance_entries','type','text'),('finance_entries','origin','text'),('finance_entries','description','text'),
    ('finance_entries','amount','numeric'),('finance_entries','status','text'),
    ('finance_entries','payment_method','text'),('finance_entries','payment_date','date'),
    ('finance_entries','notes','text')
  ) AS required(table_name,column_name,type_name) LOOP
    SELECT a.atttypid,a.atttypmod INTO actual_type,max_length FROM pg_attribute a
      WHERE a.attrelid=to_regclass('public.'||item.table_name) AND a.attname=item.column_name
        AND a.attnum>0 AND NOT a.attisdropped;
    IF NOT FOUND OR (actual_type<>item.type_name::regtype AND NOT
      (item.type_name='text' AND actual_type='varchar'::regtype)) THEN
      RAISE EXCEPTION 'Missing/incompatible column %.%. Confirm real metadata first.',item.table_name,item.column_name;
    END IF;
    IF item.table_name='finance_entries' AND item.column_name='id'
      AND actual_type='varchar'::regtype AND max_length<>-1
      AND max_length-4<length('receita-reserva-00000000-0000-4000-8000-000000000000-pagamento-'||repeat('0',32)) THEN
      RAISE EXCEPTION 'Financial ID is too short for deterministic identifiers.';
    END IF;
  END LOOP;
  IF NOT has_schema_privilege('authenticated','public','USAGE')
    OR NOT has_schema_privilege('authenticated','auth','USAGE')
    OR NOT has_function_privilege('authenticated','auth.uid()','EXECUTE')
    OR NOT has_table_privilege('authenticated','public.clients','SELECT') THEN
    RAISE EXCEPTION 'Required authenticated read privileges are absent.';
  END IF;
  FOREACH actual_type IN ARRAY ARRAY['public.reservations'::regclass::oid,'public.finance_entries'::regclass::oid] LOOP
    IF NOT has_table_privilege('authenticated',actual_type,'SELECT')
      OR NOT has_table_privilege('authenticated',actual_type,'INSERT')
      OR NOT has_table_privilege('authenticated',actual_type,'UPDATE') THEN
      RAISE EXCEPTION 'Required authenticated table/lock privileges are absent.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid=actual_type AND contype='p'
      AND conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=actual_type AND attname='id')]::smallint[]) THEN
      RAISE EXCEPTION 'Single-column primary key on ID is required.';
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION public.save_reservation_transaction(
  p_reservation jsonb, p_expected_reservation jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
DECLARE
  requested public.reservations%ROWTYPE;
  previous public.reservations%ROWTYPE;
  expected public.reservations%ROWTYPE;
  payment public.finance_entries%ROWTYPE;
  new_payment public.finance_entries%ROWTYPE;
  is_new boolean;
  is_retry boolean := false;
  paid numeric := 0;
  pending numeric := 0;
  pending_count integer := 0;
  revenue_count integer := 0;
  pending_id text;
  desired_remaining numeric;
  additional_received numeric := 0;
  input_snapshot jsonb;
  saved_snapshot jsonb;
  expected_snapshot jsonb;
  keys text[] := ARRAY['id','client_id','client_name','start_date','start_time','end_date','end_time',
    'event_type','total_value','deposit_value','remaining_value','payment_method','payment_status','reservation_status','notes'];
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Sessao autenticada obrigatoria.' USING ERRCODE='42501'; END IF;
  IF auth.uid() IS DISTINCT FROM '2ad2cecf-ac23-4747-8b80-26cfbe2cdb6e'::uuid THEN
    RAISE EXCEPTION 'Administrador nao autorizado.' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_reservation) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Dados da reserva invalidos.'; END IF;
  requested := jsonb_populate_record(NULL::public.reservations,p_reservation);
  IF requested.id IS NULL OR requested.id='' OR requested.client_id IS NULL OR requested.client_id=''
    OR requested.start_date IS NULL OR requested.end_date IS NULL
    OR requested.start_time IS NULL OR requested.end_time IS NULL
    OR requested.end_date+requested.end_time <= requested.start_date+requested.start_time
    OR requested.total_value IS NULL OR requested.total_value<=0
    OR requested.deposit_value IS NULL OR requested.deposit_value<0 OR requested.deposit_value>requested.total_value
    OR requested.remaining_value IS NULL OR requested.remaining_value<0
    OR requested.total_value::text IN ('NaN','Infinity','-Infinity')
    OR requested.deposit_value::text IN ('NaN','Infinity','-Infinity')
    OR requested.remaining_value::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION 'Datas ou valores invalidos. Nenhuma alteracao foi gravada.';
  END IF;
  IF requested.reservation_status IS NULL OR requested.reservation_status NOT IN ('Pré-reserva','Reservada','Confirmada','Cancelada') THEN
    RAISE EXCEPTION 'Status de reserva invalido.';
  END IF;
  -- Impede concorrencia com escritores legados; leituras continuam permitidas.
  LOCK TABLE public.reservations,public.finance_entries IN SHARE ROW EXCLUSIVE MODE;
  -- Only the lookup casts to UUID; stored text identifiers remain unchanged.
  PERFORM 1 FROM public.clients WHERE id=requested.client_id::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cliente nao encontrado ou sem permissao.'; END IF;
  SELECT * INTO previous FROM public.reservations WHERE id=requested.id FOR UPDATE;
  is_new := NOT FOUND;
  SELECT jsonb_object_agg(key,value) INTO input_snapshot FROM jsonb_each(to_jsonb(requested)) WHERE key=ANY(keys);
  IF NOT is_new THEN
    SELECT jsonb_object_agg(key,value) INTO saved_snapshot FROM jsonb_each(to_jsonb(previous)) WHERE key=ANY(keys);
    IF input_snapshot=saved_snapshot THEN is_retry:=true;
    ELSIF p_expected_reservation IS NULL THEN RAISE EXCEPTION 'Identificador ja utilizado. Reabra a reserva.';
    ELSE
      expected:=jsonb_populate_record(NULL::public.reservations,p_expected_reservation);
      SELECT jsonb_object_agg(key,value) INTO expected_snapshot FROM jsonb_each(to_jsonb(expected)) WHERE key=ANY(keys);
      IF saved_snapshot IS DISTINCT FROM expected_snapshot THEN RAISE EXCEPTION 'Reserva alterada em outra sessao. Reabra antes de editar.'; END IF;
    END IF;
  ELSIF p_expected_reservation IS NOT NULL THEN RAISE EXCEPTION 'Reserva a editar nao encontrada. Nenhuma nova reserva foi criada.';
  END IF;
  IF requested.reservation_status<>'Cancelada' AND EXISTS (
    SELECT 1 FROM public.reservations r WHERE r.id<>requested.id AND r.reservation_status<>'Cancelada'
      AND requested.start_date+requested.start_time<r.end_date+r.end_time
      AND requested.end_date+requested.end_time>r.start_date+r.start_time
  ) THEN RAISE EXCEPTION 'Ja existe uma reserva ativa para este periodo.'; END IF;
  FOR payment IN SELECT * FROM public.finance_entries WHERE reservation_id=requested.id FOR UPDATE LOOP
    IF payment.type IS NULL THEN RAISE EXCEPTION 'Tipo financeiro ausente. Revisao manual necessaria.'; END IF;
    IF lower(payment.type) NOT IN ('receita','revenue','entrada') THEN CONTINUE; END IF;
    revenue_count:=revenue_count+1;
    IF payment.amount IS NULL OR payment.amount<0 OR payment.amount::text IN ('NaN','Infinity','-Infinity') THEN
      RAISE EXCEPTION 'Historico financeiro invalido. Revisao manual necessaria.';
    END IF;
    IF lower(payment.status) IN ('recebido','pago') THEN paid:=paid+payment.amount;
    ELSIF lower(payment.status)='pendente' THEN
      pending:=pending+payment.amount;
      -- Zero-value historical entries are preserved, but are not payable obligations.
      IF payment.amount>0 THEN pending_count:=pending_count+1; pending_id:=payment.id::text; END IF;
    ELSE RAISE EXCEPTION 'Status financeiro desconhecido. Revisao manual necessaria.'; END IF;
  END LOOP;
  IF is_new AND revenue_count<>0 THEN RAISE EXCEPTION 'Existem lancamentos para este identificador. Revisao manual necessaria.'; END IF;
  IF NOT is_new THEN
    IF revenue_count=0 OR previous.total_value IS DISTINCT FROM paid+pending OR previous.remaining_value IS DISTINCT FROM pending
      OR previous.deposit_value IS DISTINCT FROM paid THEN
      RAISE EXCEPTION 'Valores financeiros anteriores divergentes. Nenhuma correcao automatica foi feita.';
    END IF;
    IF requested.client_id IS DISTINCT FROM previous.client_id OR requested.payment_method IS DISTINCT FROM previous.payment_method THEN
      RAISE EXCEPTION 'Cliente e forma de pagamento possuem historico. Use uma revisao financeira separada.';
    END IF;
    IF requested.deposit_value<paid THEN
      RAISE EXCEPTION 'Recebido acumulado inferior aos pagamentos ja confirmados. Nenhum recebimento foi alterado.';
    END IF;
    additional_received:=requested.deposit_value-paid;
    desired_remaining:=requested.total_value-requested.deposit_value;
    IF requested.remaining_value IS DISTINCT FROM desired_remaining THEN RAISE EXCEPTION 'Saldo solicitado diverge dos recebimentos confirmados.'; END IF;
    IF (requested.payment_status='Pago completo' AND desired_remaining<>0)
      OR (requested.payment_status='Sinal pago' AND (requested.deposit_value<=0 OR desired_remaining=0))
      OR (requested.payment_status='Pendente' AND requested.deposit_value<>0)
      OR requested.payment_status IS NULL OR requested.payment_status NOT IN ('Pendente','Sinal pago','Pago completo') THEN
      RAISE EXCEPTION 'Status de pagamento nao corresponde ao historico confirmado.';
    END IF;
    IF additional_received>0 AND (pending_count<>1 OR is_retry OR additional_received>pending
      OR requested.total_value IS DISTINCT FROM previous.total_value) THEN
      RAISE EXCEPTION 'Baixa exige pendencia unica, total inalterado e saldo suficiente. Confira os lancamentos.';
    END IF;
    IF desired_remaining<>pending THEN
      IF pending_count<>1 OR is_retry THEN RAISE EXCEPTION 'Lancamentos pendentes ambiguos. Revisao financeira separada necessaria.'; END IF;
      -- Somente obrigacao pendente; recebimentos e seus metadados sao imutaveis aqui.
      UPDATE public.finance_entries SET amount=desired_remaining
        WHERE id::text=pending_id AND reservation_id=requested.id AND lower(status)='pendente' AND amount>0;
      IF NOT FOUND THEN RAISE EXCEPTION 'Lancamento pendente nao atualizado. Operacao revertida.'; END IF;
    END IF;
    IF additional_received>0 THEN
      -- Append only the new receipt; prior receipts and the pending row ID survive.
      INSERT INTO public.finance_entries(id,reservation_id,client_id,client_name,type,origin,description,
        amount,status,payment_method,payment_date,notes)
      VALUES('receita-reserva-'||requested.id||'-pagamento-'||md5(input_snapshot::text),requested.id,
        previous.client_id,requested.client_name,'receita','reserva','Sinal - Recebimento adicional - Reserva '||requested.client_name,
        additional_received,'recebido',requested.payment_method,
        (CURRENT_TIMESTAMP AT TIME ZONE 'America/Sao_Paulo')::date,
        jsonb_build_object('operation','reservation_payment','actor_uid',auth.uid(),
          'previous_received',paid,'received_total',requested.deposit_value)::text);
    END IF;
  ELSE
    IF requested.remaining_value<>requested.total_value-requested.deposit_value OR requested.payment_status IS NULL OR NOT (
      (requested.payment_status='Pendente' AND requested.deposit_value=0)
      OR (requested.payment_status='Sinal pago' AND requested.deposit_value>0 AND requested.remaining_value>0)
      OR (requested.payment_status='Pago completo' AND requested.deposit_value=requested.total_value)
    ) THEN RAISE EXCEPTION 'Sinal, saldo e status nao correspondem. Nenhuma alteracao foi gravada.'; END IF;
  END IF;
  IF is_new THEN
    INSERT INTO public.reservations(id,client_id,client_name,start_date,start_time,end_date,end_time,event_type,
      total_value,deposit_value,remaining_value,payment_method,payment_status,reservation_status,notes)
    VALUES(requested.id,requested.client_id,requested.client_name,requested.start_date,requested.start_time,requested.end_date,
      requested.end_time,requested.event_type,requested.total_value,requested.deposit_value,requested.remaining_value,
      requested.payment_method,requested.payment_status,requested.reservation_status,requested.notes);
    FOR new_payment IN SELECT (jsonb_populate_record(NULL::public.finance_entries,j)).* FROM (
      SELECT jsonb_build_object('id','receita-reserva-'||requested.id::text||'-entrada','reservation_id',requested.id,
        'client_id',requested.client_id,'client_name',requested.client_name,'type','receita','origin','reserva',
        'description','Entrada - Reserva '||requested.client_name,'amount',requested.deposit_value,
        'status',CASE WHEN requested.deposit_value>0 THEN 'recebido' ELSE 'pendente' END,
        'payment_method',requested.payment_method,'payment_date',requested.start_date) j
      UNION ALL
      SELECT jsonb_build_object('id','receita-reserva-'||requested.id::text||'-restante','reservation_id',requested.id,
        'client_id',requested.client_id,'client_name',requested.client_name,'type','receita','origin','reserva',
        'description','Restante - Reserva '||requested.client_name,'amount',requested.remaining_value,'status','pendente',
        'payment_method',requested.payment_method,'payment_date',requested.start_date)
    ) entries LOOP
      INSERT INTO public.finance_entries(id,reservation_id,client_id,client_name,type,origin,description,amount,status,payment_method,payment_date)
      VALUES(new_payment.id,new_payment.reservation_id,new_payment.client_id,new_payment.client_name,new_payment.type,
        new_payment.origin,new_payment.description,new_payment.amount,new_payment.status,new_payment.payment_method,new_payment.payment_date);
    END LOOP;
  ELSIF NOT is_retry THEN
    UPDATE public.reservations SET client_name=requested.client_name,start_date=requested.start_date,start_time=requested.start_time,
      end_date=requested.end_date,end_time=requested.end_time,event_type=requested.event_type,total_value=requested.total_value,
      deposit_value=requested.deposit_value,remaining_value=requested.remaining_value,payment_status=requested.payment_status,
      reservation_status=requested.reservation_status,notes=requested.notes WHERE id=requested.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Reserva nao atualizada. Operacao revertida.'; END IF;
  END IF;
  RETURN jsonb_build_object('ok',true,'reservation',(SELECT to_jsonb(r) FROM public.reservations r WHERE r.id=requested.id),
    'finance_entries',(SELECT coalesce(jsonb_agg(to_jsonb(f)),'[]'::jsonb) FROM public.finance_entries f WHERE f.reservation_id=requested.id));
END; $$;
REVOKE ALL ON FUNCTION public.save_reservation_transaction(jsonb,jsonb) FROM PUBLIC,anon;
-- Remove inherited default ACLs only from this newly created function.
DO $$ DECLARE inherited_role record;
BEGIN
  FOR inherited_role IN
    SELECT DISTINCT pg_get_userbyid(acl.grantee) AS role_name
    FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
    WHERE p.oid='public.save_reservation_transaction(jsonb,jsonb)'::regprocedure
      AND acl.grantee<>0 AND acl.grantee<>p.proowner
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.save_reservation_transaction(jsonb,jsonb) FROM %I',inherited_role.role_name);
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.save_reservation_transaction(jsonb,jsonb) TO authenticated;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
    WHERE p.oid='public.save_reservation_transaction(jsonb,jsonb)'::regprocedure
      AND acl.privilege_type='EXECUTE' AND acl.grantee NOT IN
        (p.proowner,(SELECT oid FROM pg_roles WHERE rolname='authenticated'))) THEN
    RAISE EXCEPTION 'Unexpected inherited default function grant. Installation reverted; review ACL.';
  END IF;
END $$;
COMMIT;
