\ir _install.sql

CREATE TABLE public.cc_refresh (id bigint PRIMARY KEY, body text);
SET helix.tenant = 'cc-tenant';
SELECT helix_ai.register_source('public', 'cc_refresh', 'embed-v1', 'cc-refresh-rev', 'pipeline-v1');
INSERT INTO public.cc_refresh VALUES (1, 'old');

-- session_refresh_call.sql records what request_refresh did (a job id, or
-- the error it raised), so the checks can prove it genuinely ran.
CREATE TABLE public.cc_refresh_results (session text PRIMARY KEY, outcome text NOT NULL);
