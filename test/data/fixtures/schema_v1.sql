-- Schema from 8a23c71:lib/data/app_database.dart (2026-07-29), not current onCreate.
CREATE TABLE fuel_fillup (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  date_ms INTEGER NOT NULL,
  litres REAL NOT NULL,
  cost REAL NOT NULL,
  odometer_km INTEGER NOT NULL,
  location TEXT NOT NULL DEFAULT '',
  vehicle_id TEXT NOT NULL
);
CREATE TABLE expense (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  date_ms INTEGER NOT NULL,
  category TEXT NOT NULL,
  amount REAL NOT NULL,
  note TEXT NOT NULL DEFAULT '',
  vehicle_id TEXT NOT NULL
);
CREATE TABLE maintenance_item (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  icon_key TEXT NOT NULL,
  interval_km INTEGER NOT NULL,
  last_done_odo_km INTEGER NOT NULL,
  last_done_date_ms INTEGER NOT NULL,
  vehicle_id TEXT NOT NULL
);
CREATE TABLE vehicle_state (
  vehicle_id TEXT PRIMARY KEY,
  odometer_km INTEGER NOT NULL
);
CREATE TABLE saved_location (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  lat REAL NOT NULL,
  lng REAL NOT NULL
);
CREATE TABLE ride (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  start_ms INTEGER NOT NULL,
  end_ms INTEGER NOT NULL,
  distance_meters REAL NOT NULL,
  duration_sec INTEGER NOT NULL,
  avg_speed_mps REAL NOT NULL,
  max_speed_mps REAL NOT NULL,
  track_polyline TEXT NOT NULL DEFAULT '',
  start_lat REAL NOT NULL DEFAULT 0,
  start_lng REAL NOT NULL DEFAULT 0,
  end_lat REAL NOT NULL DEFAULT 0,
  end_lng REAL NOT NULL DEFAULT 0
);
INSERT INTO fuel_fillup VALUES (11, 1000, 12.5, 900, 2500, 'Fuel stop', 'bike');
INSERT INTO expense VALUES (12, 1100, 'Repair', 1500, 'Chain', 'bike');
INSERT INTO maintenance_item VALUES (13, 'Oil', 'drop', 10000, 2000, 900, 'bike');
INSERT INTO vehicle_state VALUES ('bike', 2500);
INSERT INTO saved_location VALUES (14, 'Home', 59.94, 30.31);
INSERT INTO ride VALUES (15, 1000, 5000, 12345.5, 4, 12.5, 25, 'encoded-track', 59.94, 30.31, 60, 31);
PRAGMA user_version = 1;
