-- Fitness DB schema
-- Requires MySQL 8.0.16+ (functional indexes + enforced CHECK constraints).
--
-- Conventions:
--   * All DATETIME values are stored in UTC. Convert to local time in the app.
--     DATETIME has no time zone, and DEFAULT CURRENT_TIMESTAMP uses the
--     connection's time zone. Every app connection MUST run:
--         SET time_zone = '+00:00';
--     and the app must convert user-entered times to UTC before writing.
--   * All weights are stored in kilograms (*_kg columns). users.weight_unit is
--     only a display preference; the app converts lb <-> kg at the edges.
--   * Distances are meters, durations are seconds.

CREATE DATABASE IF NOT EXISTS fitness_db
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

USE fitness_db;

-- 1. Users
CREATE TABLE IF NOT EXISTS users (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    email VARCHAR(255) NOT NULL UNIQUE,
    password_hash VARCHAR(255) NOT NULL,
    -- Copied into each JWT; incrementing it revokes all of the user's tokens
    -- (logout everywhere, password change).
    token_version INT UNSIGNED NOT NULL DEFAULT 0,
    weight_unit ENUM('kg', 'lb') NOT NULL DEFAULT 'lb', -- display preference only
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

-- 2. Workouts (Lifting Sessions)
--    A workout may have zero sets while in progress (ended_at IS NULL).
--    If a finished workout must have >= 1 set, check it in the app on "Finish".
CREATE TABLE IF NOT EXISTS workouts (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    user_id BIGINT UNSIGNED NOT NULL,
    started_at DATETIME NOT NULL,
    ended_at DATETIME NULL,
    notes TEXT NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    INDEX idx_workouts_user_date (user_id, started_at DESC),
    CONSTRAINT chk_workouts_times CHECK (ended_at IS NULL OR ended_at >= started_at)
) ENGINE=InnoDB;

-- 3. Exercises (Global + Custom)
--    user_id NULL  = built-in global exercise (seeded below)
--    user_id set   = custom exercise owned by that user
--    App rule: a set may only use an exercise where
--      exercise.user_id IS NULL OR exercise.user_id = workout.user_id
--    Enforce it on set INSERT and on UPDATE of exercise_id; the FKs alone
--    allow one user's workout to reference another user's custom exercise.
--    "Deleting" an exercise in the app should set archived_at, not DELETE the
--    row, so the user's history stays intact.
CREATE TABLE IF NOT EXISTS exercises (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    user_id BIGINT UNSIGNED NULL,
    name VARCHAR(100) NOT NULL,
    muscle_group VARCHAR(50) NULL,
    archived_at DATETIME NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    -- COALESCE so global exercises (NULL user_id) are also unique by name
    UNIQUE KEY uq_exercise_user_name ((COALESCE(user_id, 0)), name)
) ENGINE=InnoDB;

-- 4. Sets (Individual Lifting Sets)
--    set_number counts per exercise within a workout (Bench set 1, 2, 3...).
--    Either reps or duration_seconds must be given (duration = timed holds
--    like planks). Bodyweight exercises use weight_kg = 0.
CREATE TABLE IF NOT EXISTS sets (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    workout_id BIGINT UNSIGNED NOT NULL,
    exercise_id BIGINT UNSIGNED NOT NULL,
    set_number TINYINT UNSIGNED NOT NULL,
    reps SMALLINT UNSIGNED NULL,
    duration_seconds SMALLINT UNSIGNED NULL,
    weight_kg DECIMAL(6, 2) NOT NULL DEFAULT 0.00,
    rpe DECIMAL(3, 1) NULL,
    FOREIGN KEY (workout_id) REFERENCES workouts(id) ON DELETE CASCADE,
    FOREIGN KEY (exercise_id) REFERENCES exercises(id) ON DELETE RESTRICT,
    -- Also serves "load one workout" queries (workout_id is the leading column)
    UNIQUE KEY uq_sets_workout_exercise_num (workout_id, exercise_id, set_number),
    INDEX idx_sets_exercise (exercise_id),
    CONSTRAINT chk_sets_number CHECK (set_number >= 1),
    CONSTRAINT chk_sets_reps_pos CHECK (reps IS NULL OR reps > 0),
    CONSTRAINT chk_sets_duration_pos CHECK (duration_seconds IS NULL OR duration_seconds > 0),
    CONSTRAINT chk_sets_reps_or_time CHECK (reps IS NOT NULL OR duration_seconds IS NOT NULL),
    CONSTRAINT chk_sets_weight CHECK (weight_kg >= 0),
    CONSTRAINT chk_sets_rpe CHECK (rpe IS NULL OR rpe BETWEEN 1 AND 10)
) ENGINE=InnoDB;

-- 5. Runs (Cardio Sessions)
CREATE TABLE IF NOT EXISTS runs (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    user_id BIGINT UNSIGNED NOT NULL,
    started_at DATETIME NOT NULL,
    duration_seconds INT UNSIGNED NOT NULL,
    distance_meters DECIMAL(10, 2) NOT NULL,
    environment ENUM('outdoor', 'indoor') NOT NULL DEFAULT 'outdoor',
    notes TEXT NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    INDEX idx_runs_user_date (user_id, started_at DESC),
    CONSTRAINT chk_runs_distance CHECK (distance_meters >= 0)
) ENGINE=InnoDB;

-- 6. Run Routes (Optional 1:1 GPS Data)
CREATE TABLE IF NOT EXISTS run_routes (
    run_id BIGINT UNSIGNED PRIMARY KEY,
    route_json JSON NULL,              -- Array of {lat, lon, ele, t} objects
    encoded_polyline LONGTEXT NULL,    -- Compact polyline for fast map previews
    FOREIGN KEY (run_id) REFERENCES runs(id) ON DELETE CASCADE,
    CONSTRAINT chk_run_routes_has_data CHECK (route_json IS NOT NULL OR encoded_polyline IS NOT NULL)
) ENGINE=InnoDB;

-- 7. Body Weights (Daily/Periodic Weigh-Ins)
CREATE TABLE IF NOT EXISTS body_weights (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    user_id BIGINT UNSIGNED NOT NULL,
    recorded_at DATETIME NOT NULL,
    weight_kg DECIMAL(5, 2) NOT NULL,
    body_fat_pct DECIMAL(4, 1) NULL,
    notes VARCHAR(255) NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    INDEX idx_body_weights_user_date (user_id, recorded_at DESC),
    CONSTRAINT chk_body_weights_weight CHECK (weight_kg > 0),
    CONSTRAINT chk_body_weights_bf CHECK (body_fat_pct IS NULL OR body_fat_pct BETWEEN 0 AND 100)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------------
-- Deleting a user
-- ---------------------------------------------------------------------------
-- exercises.user_id cascades on user delete, but sets.exercise_id is RESTRICT
-- (to protect history). InnoDB does not guarantee which cascade runs first, so
-- a bare "DELETE FROM users" can fail. Delete in this order instead:
--
--   START TRANSACTION;
--   DELETE FROM workouts WHERE user_id = ?;   -- cascades to sets
--   DELETE FROM users    WHERE id = ?;        -- cascades to everything else
--   COMMIT;

-- ---------------------------------------------------------------------------
-- Seed data: built-in global exercises (user_id = NULL)
-- INSERT IGNORE + the unique key make this safe to re-run.
-- ---------------------------------------------------------------------------
INSERT IGNORE INTO exercises (user_id, name, muscle_group) VALUES
    -- Chest
    (NULL, 'Bench Press',             'chest'),
    (NULL, 'Incline Bench Press',     'chest'),
    (NULL, 'Dumbbell Bench Press',    'chest'),
    (NULL, 'Incline Dumbbell Press',  'chest'),
    (NULL, 'Chest Fly',               'chest'),
    (NULL, 'Push-Up',                 'chest'),
    (NULL, 'Dip',                     'chest'),
    -- Back
    (NULL, 'Deadlift',                'back'),
    (NULL, 'Pull-Up',                 'back'),
    (NULL, 'Chin-Up',                 'back'),
    (NULL, 'Lat Pulldown',            'back'),
    (NULL, 'Barbell Row',             'back'),
    (NULL, 'Dumbbell Row',            'back'),
    (NULL, 'Seated Cable Row',        'back'),
    -- Shoulders
    (NULL, 'Overhead Press',          'shoulders'),
    (NULL, 'Dumbbell Shoulder Press', 'shoulders'),
    (NULL, 'Lateral Raise',           'shoulders'),
    (NULL, 'Rear Delt Fly',           'shoulders'),
    (NULL, 'Face Pull',               'shoulders'),
    -- Legs
    (NULL, 'Back Squat',              'legs'),
    (NULL, 'Front Squat',             'legs'),
    (NULL, 'Romanian Deadlift',       'legs'),
    (NULL, 'Leg Press',               'legs'),
    (NULL, 'Lunge',                   'legs'),
    (NULL, 'Bulgarian Split Squat',   'legs'),
    (NULL, 'Leg Extension',           'legs'),
    (NULL, 'Leg Curl',                'legs'),
    (NULL, 'Hip Thrust',              'legs'),
    (NULL, 'Calf Raise',              'legs'),
    -- Arms
    (NULL, 'Barbell Curl',            'arms'),
    (NULL, 'Dumbbell Curl',           'arms'),
    (NULL, 'Hammer Curl',             'arms'),
    (NULL, 'Tricep Pushdown',         'arms'),
    (NULL, 'Skull Crusher',           'arms'),
    (NULL, 'Overhead Tricep Extension','arms'),
    -- Core
    (NULL, 'Plank',                   'core'),
    (NULL, 'Crunch',                  'core'),
    (NULL, 'Hanging Leg Raise',       'core'),
    (NULL, 'Russian Twist',           'core');
