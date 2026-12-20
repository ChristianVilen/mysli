CREATE TABLE IF NOT EXISTS daily_checks (
  day TEXT NOT NULL,
  daily_hash TEXT NOT NULL,
  app_version TEXT NOT NULL,
  PRIMARY KEY (day, daily_hash)
) WITHOUT ROWID;
