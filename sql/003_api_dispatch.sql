-- 003_api_dispatch.sql: one entry point for all dashboard endpoints.
-- n8n checks the API key and calls api_call(route, environment, coach id, coach key, arguments).
-- Adding an endpoint = one webhook node in n8n + one WHEN line here. Idempotent.
CREATE OR REPLACE FUNCTION api_call(p_route text, p_env text, p_coach text, p_key text, p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  a jsonb := CASE WHEN jsonb_typeof(p_args) = 'object' THEN p_args ELSE '{}'::jsonb END;
BEGIN
  CASE p_route
    WHEN 'coach/register' THEN
      RETURN api_coach_register(a->>'environment', a->>'coach_id', a->>'name');
    WHEN 'connection' THEN
      RETURN api_connection(p_env, p_coach, p_key);
    WHEN 'conversations' THEN
      RETURN api_conversations(p_env, p_coach, p_key, a->>'filter', a->>'search', a->>'limit', a->>'cursor');
    ELSE
      RETURN api_error(404, 'not_found', 'Unknown endpoint.');
  END CASE;
END $$;
