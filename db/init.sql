-- Auto-init schema for HuertoUP
-- Postgres 16

-- Extensions
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- =========================================
-- Tables
-- =========================================

CREATE TABLE IF NOT EXISTS users (
  id SERIAL PRIMARY KEY,
  name TEXT NOT NULL CHECK (char_length(trim(name)) >= 2),
  email TEXT NOT NULL UNIQUE CHECK (position('@' in email) > 1),
  password TEXT NOT NULL, -- stored as hashed (see trigger)
  created_at TIMESTAMP DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS plant_catalog (
  id SERIAL PRIMARY KEY,
  common_name TEXT NOT NULL UNIQUE CHECK (char_length(trim(common_name)) >= 2),
  scientific_name TEXT,
  type TEXT NOT NULL CHECK (type IN ('Hortaliza','Aromatica','Frutal','Decorativa')),
  light TEXT,
  water TEXT,
  harvest TEXT,
  tip TEXT
);

CREATE TABLE IF NOT EXISTS user_plants (
  id SERIAL PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  plant_id INTEGER NOT NULL REFERENCES plant_catalog(id) ON DELETE CASCADE,
  nickname TEXT CHECK (nickname IS NULL OR char_length(trim(nickname)) >= 2),
  current_moisture INTEGER DEFAULT 98 CHECK (current_moisture BETWEEN 0 AND 100),
  planted_date DATE DEFAULT CURRENT_DATE CHECK (planted_date <= CURRENT_DATE),
  UNIQUE (user_id, plant_id, nickname)
);

-- =========================================
-- Audit log (centralized)
-- =========================================

CREATE TABLE IF NOT EXISTS audit_log (
  id BIGSERIAL PRIMARY KEY,
  table_name TEXT NOT NULL,
  operation TEXT NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE')),
  record_id TEXT NOT NULL,
  changed_by TEXT DEFAULT current_user,
  changed_at TIMESTAMP DEFAULT NOW(),
  client_ip INET,
  new_data JSONB,
  old_data JSONB
);

-- =========================================
-- Triggers: encryption and business rules
-- =========================================

-- Hash password before insert/update
CREATE OR REPLACE FUNCTION trg_users_hash_password()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' OR (TG_OP = 'UPDATE' AND NEW.password IS DISTINCT FROM OLD.password) THEN
    -- Use bcrypt via pgcrypto
    NEW.password := crypt(NEW.password, gen_salt('bf'));
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS users_hash_password ON users;
CREATE TRIGGER users_hash_password
BEFORE INSERT OR UPDATE OF password ON users
FOR EACH ROW EXECUTE FUNCTION trg_users_hash_password();

-- Enforce business rules in user_plants
CREATE OR REPLACE FUNCTION trg_user_plants_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.current_moisture < 0 OR NEW.current_moisture > 100 THEN
    RAISE EXCEPTION 'current_moisture must be between 0 and 100';
  END IF;

  IF NEW.planted_date > CURRENT_DATE THEN
    RAISE EXCEPTION 'planted_date cannot be in the future';
  END IF;

  IF NEW.nickname IS NOT NULL AND char_length(trim(NEW.nickname)) < 2 THEN
    RAISE EXCEPTION 'nickname must be at least 2 characters';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS user_plants_rules ON user_plants;
CREATE TRIGGER user_plants_rules
BEFORE INSERT OR UPDATE ON user_plants
FOR EACH ROW EXECUTE FUNCTION trg_user_plants_rules();

-- =========================================
-- Audit triggers (3 entities)
-- =========================================

CREATE OR REPLACE FUNCTION trg_audit_log()
RETURNS TRIGGER AS $$
DECLARE
  v_id TEXT;
BEGIN
  IF (TG_OP = 'INSERT') THEN
    v_id := COALESCE(NEW.id::text, '');
    INSERT INTO audit_log(table_name, operation, record_id, client_ip, new_data)
    VALUES (TG_TABLE_NAME, TG_OP, v_id, inet_client_addr(), to_jsonb(NEW));
    RETURN NEW;
  ELSIF (TG_OP = 'UPDATE') THEN
    v_id := COALESCE(NEW.id::text, '');
    INSERT INTO audit_log(table_name, operation, record_id, client_ip, new_data, old_data)
    VALUES (TG_TABLE_NAME, TG_OP, v_id, inet_client_addr(), to_jsonb(NEW), to_jsonb(OLD));
    RETURN NEW;
  ELSIF (TG_OP = 'DELETE') THEN
    v_id := COALESCE(OLD.id::text, '');
    INSERT INTO audit_log(table_name, operation, record_id, client_ip, old_data)
    VALUES (TG_TABLE_NAME, TG_OP, v_id, inet_client_addr(), to_jsonb(OLD));
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS audit_users ON users;
CREATE TRIGGER audit_users
AFTER INSERT OR UPDATE OR DELETE ON users
FOR EACH ROW EXECUTE FUNCTION trg_audit_log();

DROP TRIGGER IF EXISTS audit_plant_catalog ON plant_catalog;
CREATE TRIGGER audit_plant_catalog
AFTER INSERT OR UPDATE OR DELETE ON plant_catalog
FOR EACH ROW EXECUTE FUNCTION trg_audit_log();

DROP TRIGGER IF EXISTS audit_user_plants ON user_plants;
CREATE TRIGGER audit_user_plants
AFTER INSERT OR UPDATE OR DELETE ON user_plants
FOR EACH ROW EXECUTE FUNCTION trg_audit_log();

-- =========================================
-- Stored procedures (business rules + transactions)
-- =========================================

CREATE OR REPLACE PROCEDURE sp_register_user(
  p_name TEXT,
  p_email TEXT,
  p_password TEXT
)
LANGUAGE plpgsql
AS $$
BEGIN
  BEGIN
    INSERT INTO users(name, email, password)
    VALUES (p_name, p_email, p_password);
    COMMIT;
  EXCEPTION WHEN unique_violation THEN
    ROLLBACK;
    RAISE EXCEPTION 'Email already registered';
  WHEN others THEN
    ROLLBACK;
    RAISE;
  END;
END;
$$;

CREATE OR REPLACE PROCEDURE sp_add_user_plant(
  p_user_id INT,
  p_common_name TEXT,
  p_nickname TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
  v_plant_id INT;
BEGIN
  BEGIN
    SELECT id INTO v_plant_id
    FROM plant_catalog
    WHERE lower(common_name) = lower(p_common_name);

    IF v_plant_id IS NULL THEN
      RAISE EXCEPTION 'Plant not found in catalog';
    END IF;

    INSERT INTO user_plants(user_id, plant_id, nickname, current_moisture, planted_date)
    VALUES (p_user_id, v_plant_id, p_nickname, 98, CURRENT_DATE);

    COMMIT;
  EXCEPTION WHEN others THEN
    ROLLBACK;
    RAISE;
  END;
END;
$$;

-- =========================================
-- Reports (views)
-- =========================================

-- 1) Count of plants per user
CREATE OR REPLACE VIEW vw_user_plant_counts AS
SELECT
  u.id AS user_id,
  u.name AS user_name,
  u.email,
  COUNT(up.id) AS total_plants
FROM users u
LEFT JOIN user_plants up ON up.user_id = u.id
GROUP BY u.id, u.name, u.email;

-- 2) Plant catalog usage + moisture stats
CREATE OR REPLACE VIEW vw_catalog_usage AS
SELECT
  pc.id AS plant_id,
  pc.common_name,
  pc.type,
  COUNT(up.id) AS times_planted,
  ROUND(AVG(up.current_moisture)::numeric, 2) AS avg_moisture
FROM plant_catalog pc
LEFT JOIN user_plants up ON up.plant_id = pc.id
GROUP BY pc.id, pc.common_name, pc.type;

-- =========================================
-- Seed data (optional)
-- =========================================

INSERT INTO plant_catalog (common_name, scientific_name, type, light, water, harvest, tip) VALUES
('Tomate', 'Solanum lycopersicum', 'Hortaliza', 'Sol directo', 'Frecuente', '90 dias', 'Usa tutores para que la planta no se caiga.'),
('Albahaca', 'Ocimum basilicum', 'Aromatica', 'Semisombra', 'Regular', '45 dias', 'Corta las flores para que la planta viva mas tiempo.'),
('Menta', 'Mentha spicata', 'Aromatica', 'Sombra parcial', 'Alta', 'Todo el ano', 'Es muy invasiva: mejor mantenla en una maceta propia.')
ON CONFLICT (common_name) DO NOTHING;
