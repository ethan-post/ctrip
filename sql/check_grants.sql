-- Which roles can actually reach ops? Run in the Supabase SQL editor.
-- Expect anon/authenticated = t t t. service_role = f f f is the cause of 42501.
select r.rolname,
       has_schema_privilege(r.rolname,'ops','usage')                                             as usage_ops,
       has_function_privilege(r.rolname,'ops.fn_quote_options(text,date,timestamptz)','execute') as exec_quote,
       has_function_privilege(r.rolname,'ops.fn_validate_quote(jsonb)','execute')                as exec_validate
from pg_roles r
where r.rolname in ('anon','authenticated','service_role')
order by 1;
