-- DanRems' own store: schema danrems in database cc_log on the home Postgres,
-- owned by role danrems_app (same pattern as dailydrill and icantwait).
-- Safe to rerun.

CREATE TABLE IF NOT EXISTS danrems.items (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    title        text NOT NULL,
    -- The kind decides what being late means: safety nags and never slides,
    -- maintenance gets grace_days and then escalates, cleaning is never
    -- overdue and is ranked by how stale it is.
    kind         text NOT NULL DEFAULT 'other'
                 CHECK (kind IN ('safety','maintenance','cleaning','body','personal','money','other')),  -- body added 2026-12-23 by ALTER
    place        text,
    notes        text,
    points       numeric(4,1),
    priority     text CHECK (priority IN ('high','medium','low')),
    fun          boolean NOT NULL DEFAULT false,
    wip          boolean NOT NULL DEFAULT false,
    outdoor      boolean NOT NULL DEFAULT false,
    -- Repeat: NULL repeat_every means one-time.
    repeat_every integer CHECK (repeat_every > 0),
    repeat_unit  text CHECK (repeat_unit IN ('day','week','month','year')),
    -- 'done' counts the next one from when it was last done (chores);
    -- 'date' keeps to the calendar (trash day, tax deadlines).
    repeat_from  text NOT NULL DEFAULT 'done' CHECK (repeat_from IN ('done','date')),
    grace_days   integer,
    lands_on     smallint CHECK (lands_on BETWEEN 1 AND 7),      -- 1 = Sunday
    season_from  smallint CHECK (season_from BETWEEN 1 AND 12),  -- active months, may wrap the year
    season_to    smallint CHECK (season_to BETWEEN 1 AND 12),
    rotation     text[] NOT NULL DEFAULT '{}',                   -- next turn first
    questions    text[] NOT NULL DEFAULT '{}',
    due          date,
    due_time     time,
    last_done    timestamptz,
    done_at      timestamptz,   -- a one-time item that is finished
    stopped_at   timestamptz,   -- a repeating item that was retired
    deleted_at   timestamptz,   -- tombstone, so other devices learn of a delete
    apple_id     text UNIQUE,   -- the Apple Reminders item it was imported from
    apple_list   text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    updated_at   timestamptz NOT NULL DEFAULT now(),
    CHECK ((repeat_every IS NULL) = (repeat_unit IS NULL))
);
-- Devices sync by asking for everything changed since their last pull.
CREATE INDEX IF NOT EXISTS items_updated_at ON danrems.items (updated_at);

CREATE TABLE IF NOT EXISTS danrems.completions (
    id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),   -- made on the device, so it can be created offline
    item_id    uuid NOT NULL REFERENCES danrems.items(id) ON DELETE CASCADE,
    done_at    timestamptz NOT NULL,
    turn       text,          -- which rotation turn was done
    answers    text,          -- answers to the item's questions
    apple_id   text UNIQUE,
    deleted_at timestamptz,   -- "Mark Not Done"
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS completions_item ON danrems.completions (item_id, done_at DESC);
CREATE INDEX IF NOT EXISTS completions_updated_at ON danrems.completions (updated_at);

CREATE OR REPLACE FUNCTION danrems.touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at := now(); RETURN NEW; END $$;
DROP TRIGGER IF EXISTS items_touch ON danrems.items;
CREATE TRIGGER items_touch BEFORE UPDATE ON danrems.items
    FOR EACH ROW EXECUTE FUNCTION danrems.touch();
DROP TRIGGER IF EXISTS completions_touch ON danrems.completions;
CREATE TRIGGER completions_touch BEFORE UPDATE ON danrems.completions
    FOR EACH ROW EXECUTE FUNCTION danrems.touch();
