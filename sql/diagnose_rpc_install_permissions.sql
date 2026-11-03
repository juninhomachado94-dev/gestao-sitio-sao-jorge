-- Optional final metadata diagnostic only. Never installs or grants anything.
-- Default function ACLs and the SQL Editor execution role were not in the earlier JSON.
WITH installer AS (
  SELECT oid,rolname,rolsuper,rolbypassrls FROM pg_catalog.pg_roles WHERE rolname='postgres'
)
SELECT jsonb_build_object(
  'execution_role',current_user,
  'expected_installer',(SELECT to_jsonb(i)-'oid' FROM installer i),
  'execution_can_create_public',pg_catalog.has_schema_privilege(current_user,'public','CREATE'),
  'execution_can_use_public',pg_catalog.has_schema_privilege(current_user,'public','USAGE'),
  'execution_can_use_plpgsql',pg_catalog.has_language_privilege(current_user,'plpgsql','USAGE'),
  'postgres_function_default_acls',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'creator',pg_catalog.pg_get_userbyid(d.defaclrole),
    'scope',CASE WHEN d.defaclnamespace=0 THEN 'GLOBAL' ELSE n.nspname END,
    'acl',d.defaclacl,
    'grants',(SELECT jsonb_agg(jsonb_build_object(
      'grantee',CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee) END,
      'privilege',a.privilege_type,'grant_option',a.is_grantable))
      FROM pg_catalog.aclexplode(d.defaclacl) a)
  )) FROM pg_catalog.pg_default_acl d JOIN installer i ON i.oid=d.defaclrole
    LEFT JOIN pg_catalog.pg_namespace n ON n.oid=d.defaclnamespace
    WHERE d.defaclobjtype='f' AND (d.defaclnamespace=0 OR n.nspname='public')),'[]'::jsonb)
) AS diagnostico_instalacao;
