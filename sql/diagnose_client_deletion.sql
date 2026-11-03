-- Read-only metadata. Prepared for manual review; not executed in production.
SELECT current_user AS installer,
  r.rolsuper,r.rolbypassrls,
  has_schema_privilege(current_user,'public','CREATE') AS can_create_public
FROM pg_roles r WHERE r.rolname=current_user;

SELECT n.nspname,c.relname,c.relkind,c.relrowsecurity,c.relforcerowsecurity,
  pg_get_userbyid(c.relowner) AS owner,
  has_table_privilege(current_user,c.oid,'SELECT') AS can_read,
  has_table_privilege(current_user,c.oid,'UPDATE') AS can_lock_for_inventory,
  has_table_privilege(current_user,c.oid,'DELETE') AS can_delete
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE (n.nspname='public' AND c.relname IN
  ('clients','reservations','finance_entries','generated_contracts','checkout_checklists','checkout_occurrences'))
  OR (n.nspname='storage' AND c.relname='objects');

SELECT table_schema,table_name,column_name,data_type,udt_name,is_nullable
FROM information_schema.columns
WHERE (table_schema='public' AND table_name IN
  ('clients','reservations','finance_entries','generated_contracts','checkout_checklists','checkout_occurrences'))
  OR (table_schema='storage' AND table_name='objects')
ORDER BY table_schema,table_name,ordinal_position;

SELECT con.conrelid::regclass AS source_table,con.confrelid::regclass AS referenced_table,
  con.conname,con.contype,pg_get_constraintdef(con.oid) AS definition
FROM pg_constraint con
WHERE con.conrelid IN (to_regclass('public.clients'),to_regclass('public.reservations'))
  OR con.confrelid IN (to_regclass('public.clients'),to_regclass('public.reservations'));

SELECT tgrelid::regclass AS target,tgname,pg_get_triggerdef(oid) AS definition
FROM pg_trigger WHERE NOT tgisinternal AND tgrelid IN
  (to_regclass('public.clients'),to_regclass('public.reservations'));

SELECT ev_class::regclass AS target,rulename,pg_get_ruledef(oid) AS definition
FROM pg_rewrite WHERE rulename<>'_RETURN' AND ev_class IN
  (to_regclass('public.clients'),to_regclass('public.reservations'));

SELECT inhrelid::regclass AS child,inhparent::regclass AS parent
FROM pg_inherits WHERE inhrelid IN (to_regclass('public.clients'),to_regclass('public.reservations'))
  OR inhparent IN (to_regclass('public.clients'),to_regclass('public.reservations'));

SELECT p.oid::regprocedure AS signature,pg_get_userbyid(p.proowner) AS owner,
  p.prosecdef,p.proacl,md5(pg_get_functiondef(p.oid)) AS definition_hash
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.proname='delete_client_transaction';

SELECT pg_get_userbyid(roleid) AS granted_role,pg_get_userbyid(member) AS member,admin_option
FROM pg_auth_members WHERE roleid IN
  (SELECT oid FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role'));
