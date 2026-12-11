-- Canonical listing of everything the helix extension defines, used by
-- ci/upgrade-check.sh to prove an upgraded install equals a fresh one.
-- Owner-independent: both databases are created by the same role.
\pset format unaligned
\pset tuples_only on
SELECT 'member ' || pg_describe_object(classid, objid, objsubid)
FROM pg_depend
WHERE refclassid = 'pg_extension'::regclass
  AND refobjid = (SELECT oid FROM pg_extension WHERE extname = 'helix')
  AND deptype = 'e'
ORDER BY 1;
SELECT 'function ' || p.oid::regprocedure || E'\n' || pg_get_functiondef(p.oid) || E'\nacl ' || coalesce(p.proacl::text, 'default')
FROM pg_proc p WHERE p.pronamespace = 'helix_ai'::regnamespace
ORDER BY p.oid::regprocedure::text;
SELECT 'relation ' || c.relname || ' kind=' || c.relkind::text || ' rls=' || c.relrowsecurity || ' force=' || c.relforcerowsecurity
       || ' acl=' || coalesce(c.relacl::text, 'default')
FROM pg_class c WHERE c.relnamespace = 'helix_ai'::regnamespace
ORDER BY c.relname;
SELECT 'column ' || c.relname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
       || ' notnull=' || a.attnotnull || ' identity=' || a.attidentity::text
       || ' default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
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
SELECT 'schema acl ' || coalesce(nspacl::text, 'default') FROM pg_namespace WHERE nspname = 'helix_ai';
