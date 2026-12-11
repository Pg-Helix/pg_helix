-- Canonical listing of everything the helix extension defines, used by
-- ci/upgrade-check.sh to prove an upgraded install equals a fresh one.
-- Includes owners: both installs run the post-install ownership script.
\pset format unaligned
\pset tuples_only on
SELECT 'member ' || pg_describe_object(classid, objid, objsubid)
FROM pg_depend
WHERE refclassid = 'pg_extension'::regclass
  AND refobjid = (SELECT oid FROM pg_extension WHERE extname = 'helix')
  AND deptype = 'e'
ORDER BY 1;
SELECT 'function ' || p.oid::regprocedure || E'\n' || pg_get_functiondef(p.oid) || E'\nacl ' || coalesce(p.proacl::text, 'default') || ' owner=' || pg_get_userbyid(p.proowner)
FROM pg_proc p WHERE p.pronamespace = 'helix_ai'::regnamespace
ORDER BY p.oid::regprocedure::text;
SELECT 'relation ' || c.relname || ' kind=' || c.relkind::text || ' rls=' || c.relrowsecurity || ' force=' || c.relforcerowsecurity
       || ' acl=' || coalesce(c.relacl::text, 'default') || ' owner=' || pg_get_userbyid(c.relowner)
       || ' options=' || coalesce(c.reloptions::text, '')
FROM pg_class c WHERE c.relnamespace = 'helix_ai'::regnamespace
ORDER BY c.relname;
SELECT 'column ' || c.relname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
       || ' notnull=' || a.attnotnull || ' identity=' || a.attidentity::text
       || ' default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
       || ' acl=' || coalesce(a.attacl::text, 'default')
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
WHERE c.relnamespace = 'helix_ai'::regnamespace AND a.attnum > 0 AND NOT a.attisdropped
ORDER BY c.relname, a.attname;
SELECT 'view ' || c.relname || ' ' || pg_get_viewdef(c.oid) || ' options=' || coalesce(c.reloptions::text, '')
FROM pg_class c WHERE c.relnamespace = 'helix_ai'::regnamespace AND c.relkind = 'v'
ORDER BY c.relname;
SELECT 'index ' || pg_get_indexdef(i.indexrelid)
FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
WHERE c.relnamespace = 'helix_ai'::regnamespace
ORDER BY 1;
SELECT 'constraint ' || conrelid::regclass || ' ' || conname || ' ' || pg_get_constraintdef(oid)
FROM pg_constraint WHERE connamespace = 'helix_ai'::regnamespace
ORDER BY 1;
SELECT 'policy ' || tablename || ' ' || policyname || ' ' || permissive || ' ' || array_to_string(roles, ',') || ' ' || cmd
       || ' using=' || coalesce(qual, '') || ' check=' || coalesce(with_check, '')
FROM pg_policies WHERE schemaname = 'helix_ai'
ORDER BY 1;
SELECT 'enum ' || t.typname || ' ' || string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder)
FROM pg_type t JOIN pg_enum e ON e.enumtypid = t.oid
WHERE t.typnamespace = 'helix_ai'::regnamespace
GROUP BY t.typname ORDER BY 1;
SELECT 'schema acl ' || coalesce(nspacl::text, 'default') || ' owner=' || pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'helix_ai';
SELECT 'type ' || t.typname || ' owner=' || pg_get_userbyid(t.typowner)
FROM pg_type t WHERE t.typnamespace = 'helix_ai'::regnamespace AND t.typtype = 'e'
ORDER BY 1;
-- pg_init_privs decides what pg_dump emits for extension objects' privileges.
-- Only grants to someone other than the grantor are listed: the owner's own
-- entry names whoever owned the object when the privilege last changed (the
-- installing superuser on a fresh install, helix_owner when an upgrade
-- script runs on a hardened install), so it differs by design.
SELECT 'init_privs ' || pg_describe_object(i.classoid, i.objoid, i.objsubid) || ' ' || i.privtype::text || ' '
       || coalesce((SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END
                                      || ':' || a.privilege_type, ',' ORDER BY 1)
                    FROM aclexplode(i.initprivs) AS a WHERE a.grantee <> a.grantor), '')
FROM pg_init_privs i
JOIN pg_depend d ON d.classid = i.classoid AND d.objid = i.objoid AND d.deptype = 'e'
WHERE d.refclassid = 'pg_extension'::regclass
  AND d.refobjid = (SELECT oid FROM pg_extension WHERE extname = 'helix')
ORDER BY 1;
SELECT 'extconfig ' || c.oid::regclass || ' filter=' || coalesce(e.extcondition[i], '')
FROM pg_extension e, generate_subscripts(e.extconfig, 1) AS i
JOIN pg_class c ON true
WHERE e.extname = 'helix' AND c.oid = e.extconfig[i]
ORDER BY 1;
SELECT 'event trigger ' || evtname || ' on ' || evtevent || ' tags=' || coalesce(evttags::text, '') || ' enabled=' || evtenabled::text
       || ' function=' || evtfoid::regprocedure || ' owner=' || pg_get_userbyid(evtowner)
FROM pg_event_trigger WHERE evtfoid IN (SELECT oid FROM pg_proc WHERE pronamespace = 'helix_ai'::regnamespace)
ORDER BY 1;
