-- 004_m1_lock.sql: until the AI setter exists (milestone 2), nothing is sent automatically.
-- The trial "reply" is an echo of the lead's own text and must never reach a real lead.
-- While this lock is in place every coach is paused: incoming messages are stored and shown
-- in the dashboard, and the wait/claim/send path is never entered.
-- Milestone 2 removes it with: DROP TRIGGER m1_setter_lock ON coaches;
-- Idempotent.
ALTER TABLE coaches ALTER COLUMN paused SET DEFAULT true;

CREATE OR REPLACE FUNCTION trg_m1_setter_lock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.paused := true;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS m1_setter_lock ON coaches;
CREATE TRIGGER m1_setter_lock BEFORE INSERT OR UPDATE ON coaches
  FOR EACH ROW EXECUTE FUNCTION trg_m1_setter_lock();

UPDATE coaches SET paused = true WHERE NOT paused;
