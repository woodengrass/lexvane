CREATE TABLE IF NOT EXISTS reports (
  id TEXT PRIMARY KEY COLLATE NOCASE NOT NULL,
  payload TEXT NOT NULL CHECK (json_valid(payload)),
  received_at INTEGER NOT NULL DEFAULT (unixepoch()),
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'resolved', 'dismissed'))
) STRICT;

CREATE INDEX IF NOT EXISTS reports_age ON reports(received_at);
CREATE INDEX IF NOT EXISTS reports_queue ON reports(status, received_at);

CREATE VIEW IF NOT EXISTS report_counts AS
SELECT json_remove(payload, '$.note', '$.issue') AS target,
       count(*) AS total, sum(status='pending') AS pending
FROM reports GROUP BY target;

CREATE TABLE IF NOT EXISTS bug_reports (
  id TEXT PRIMARY KEY COLLATE NOCASE NOT NULL,
  payload TEXT NOT NULL CHECK (json_valid(payload)),
  received_at INTEGER NOT NULL DEFAULT (unixepoch()),
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'resolved', 'dismissed'))
) STRICT;

CREATE INDEX IF NOT EXISTS bug_reports_age ON bug_reports(received_at);
