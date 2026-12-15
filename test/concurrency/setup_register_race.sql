\ir _install.sql

-- Two tenants, one table neither has registered.
INSERT INTO helix_ai.tenant_member (tenant, member) VALUES ('cc-a', NULL), ('cc-b', NULL);
CREATE TABLE public.cc_reg (id int PRIMARY KEY, body text);
CREATE TABLE public.cc_reg_results (session text PRIMARY KEY, outcome text NOT NULL);
