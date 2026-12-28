-- Reported station: a client may say which machine it runs on, and the audit log keeps it.
-- The API puts the name in the session context, so every audit entry gets it and no procedure changes.
-- It is what the client says about itself: useful for tracing, not a proof of identity.
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 12_reported_station.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
IF COL_LENGTH('coord.audit_log', 'reported_station') IS NULL
    ALTER TABLE coord.audit_log ADD reported_station NVARCHAR(64) NULL
        CONSTRAINT df_audit_log_reported_station DEFAULT CONVERT(NVARCHAR(64), SESSION_CONTEXT(N'station'));
GO

-- run_timeline: as in 04_timeline_and_recovery.sql, plus the station.
CREATE OR ALTER VIEW coord.run_timeline
AS
WITH anc AS (
    SELECT task_id, task_id AS ancestor_id FROM coord.tasks
    UNION ALL
    SELECT t.task_id, anc.ancestor_id
    FROM coord.tasks t JOIN anc ON t.parent_task_id = anc.task_id
)
SELECT
    a.id,
    a.at,
    CASE WHEN a.task_id LIKE N'%-%-%'
         THEN SUBSTRING(a.task_id, CHARINDEX(N'-', a.task_id) + 1,
              CHARINDEX(N'-', a.task_id, CHARINDEX(N'-', a.task_id) + 1) - CHARINDEX(N'-', a.task_id) - 1) END AS run_id,
    a.task_id,
    a.actor,
    a.reported_station,
    a.action,
    a.state_before,
    a.state_after,
    COALESCE(a.reason, sr.reason) AS reason,
    sr.task_id AS stopped_root
FROM coord.audit_log a
OUTER APPLY (
    SELECT TOP (1) s.reason, s.task_id
    FROM coord.stops s
    JOIN anc ON anc.task_id = a.task_id AND anc.ancestor_id = s.task_id
    WHERE a.action = 'stop' AND s.at <= a.at
    ORDER BY s.at DESC
) sr;
GO

-- "lease_expired" is written under the previous holder, during another client's request.
-- That client's station would be wrong there, so the entry has none.
CREATE OR ALTER TRIGGER coord.audit_log_station ON coord.audit_log AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE a SET reported_station = NULL
    FROM coord.audit_log a JOIN inserted i ON i.id = a.id
    WHERE i.action = 'lease_expired';
END;
GO
