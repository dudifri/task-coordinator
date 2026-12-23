-- Readable history views, release and resume, lease-expiry logging.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 04_timeline_and_recovery.sql

USE $(DbName);
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO

-- 1. Informational reason column. Existing INSERTs use explicit column lists, so they are unaffected.
IF COL_LENGTH('coord.audit_log', 'reason') IS NULL
    ALTER TABLE coord.audit_log ADD reason NVARCHAR(400) NULL;
GO

-- 2. Timeline view. Order with: SELECT * FROM coord.run_timeline WHERE run_id = 'r4' ORDER BY at, id;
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

-- 3. Current state per task. effective_state shows what the stored status alone hides.
CREATE OR ALTER VIEW coord.task_state
AS
SELECT
    t.task_id,
    CASE WHEN t.task_id LIKE N'%-%-%'
         THEN SUBSTRING(t.task_id, CHARINDEX(N'-', t.task_id) + 1,
              CHARINDEX(N'-', t.task_id, CHARINDEX(N'-', t.task_id) + 1) - CHARINDEX(N'-', t.task_id) - 1) END AS run_id,
    t.parent_task_id,
    t.status,
    t.stopped,
    t.claimed_by,
    t.lease_expires_at,
    CASE WHEN t.stopped = 1 THEN N'stopped'
         WHEN t.status = 'claimed' AND t.lease_expires_at < SYSDATETIME() THEN N'lease_expired'
         ELSE t.status END AS effective_state,
    t.completion_count
FROM coord.tasks t;
GO

-- 4. Release a claim held by this station (give up work). Needs a reason.
CREATE OR ALTER PROCEDURE coord.release_task
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @reason NVARCHAR(400)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @reason IS NULL OR LEN(LTRIM(RTRIM(@reason))) = 0 THROW 50011, 'reason is required.', 1;

    DECLARE @before NVARCHAR(40);
    DECLARE @rows INT = 0;

    BEGIN TRAN;
    SELECT @before = status FROM coord.tasks WITH (UPDLOCK, HOLDLOCK) WHERE task_id = @task_id;
    IF @before IS NULL
    BEGIN
        COMMIT;
        SELECT CAST(0 AS BIT) AS released, N'unknown_task' AS reason;
        RETURN;
    END

    UPDATE coord.tasks
    SET status = 'available', claimed_by = NULL, lease_expires_at = NULL
    WHERE task_id = @task_id AND status = 'claimed' AND claimed_by = @station;
    SET @rows = @@ROWCOUNT;

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
    VALUES (@task_id, @station,
            CASE WHEN @rows = 1 THEN 'release' ELSE 'release_denied' END,
            @before,
            CASE WHEN @rows = 1 THEN 'available' ELSE @before END,
            @reason);
    COMMIT;
    SELECT CAST(@rows AS BIT) AS released, CASE WHEN @rows = 1 THEN N'ok' ELSE N'not_held_by_station' END AS reason;
END;
GO

-- 5. Resume a stopped task and its dependents (owner only; coord_client is denied below).
--    Tasks that were claimed go back to available. Completed tasks stay done.
CREATE OR ALTER PROCEDURE coord.resume_task
    @task_id NVARCHAR(128),
    @reason NVARCHAR(400),
    @actor NVARCHAR(128) = N'owner'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @reason IS NULL OR LEN(LTRIM(RTRIM(@reason))) = 0 THROW 50012, 'reason is required.', 1;

    DECLARE @res TABLE (task_id NVARCHAR(128) PRIMARY KEY, before_status NVARCHAR(40), after_status NVARCHAR(40));

    BEGIN TRAN;
    WITH tree AS (
        SELECT task_id FROM coord.tasks WHERE task_id = @task_id
        UNION ALL
        SELECT t.task_id FROM coord.tasks t JOIN tree ON t.parent_task_id = tree.task_id
    )
    UPDATE t
    SET stopped = 0,
        status = CASE WHEN t.status = 'claimed' THEN 'available' ELSE t.status END,
        claimed_by = CASE WHEN t.status = 'claimed' THEN NULL ELSE t.claimed_by END,
        lease_expires_at = CASE WHEN t.status = 'claimed' THEN NULL ELSE t.lease_expires_at END
    OUTPUT inserted.task_id, deleted.status, inserted.status INTO @res (task_id, before_status, after_status)
    FROM coord.tasks t
    WHERE t.task_id IN (SELECT task_id FROM tree) AND t.stopped = 1;

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
    SELECT r.task_id, @actor, 'resume', 'stopped', r.after_status, @reason FROM @res r;
    COMMIT;
    SELECT task_id, after_status AS status FROM @res ORDER BY task_id;
END;
GO
DENY EXECUTE ON OBJECT::coord.resume_task TO coord_client;
GO

-- 6. claim_task: identical to 02_coordinator.sql except that taking over an expired lease
--    now writes a 'lease_expired' audit row for the previous holder.
CREATE OR ALTER PROCEDURE coord.claim_task
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @lease_seconds INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @lease_seconds IS NULL OR @lease_seconds <= 0 THROW 50001, 'lease_seconds must be positive.', 1;

    DECLARE @now DATETIME2 = SYSDATETIME();
    DECLARE @req NVARCHAR(128);
    DECLARE @ok BIT = 0;
    DECLARE @before NVARCHAR(40);
    DECLARE @prev_by NVARCHAR(128);
    DECLARE @prev_exp DATETIME2;
    DECLARE @rows INT = 0;

    BEGIN TRAN;

    SELECT @req = requires_approval_id, @before = status, @prev_by = claimed_by, @prev_exp = lease_expires_at
    FROM coord.tasks WITH (UPDLOCK, HOLDLOCK)
    WHERE task_id = @task_id;

    IF @before IS NULL
    BEGIN
        COMMIT;
        SELECT CAST(0 AS BIT) AS claimed, N'unknown_task' AS reason;
        RETURN;
    END

    IF @req IS NOT NULL AND NOT EXISTS (SELECT 1 FROM coord.approvals WHERE action_id = @req AND revoked_at IS NULL)
    BEGIN
        INSERT coord.claims (task_id, station, succeeded) VALUES (@task_id, @station, 0);
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
        VALUES (@task_id, @station, 'claim_denied', @before, @before);
        COMMIT;
        SELECT CAST(0 AS BIT) AS claimed, N'approval_missing' AS reason;
        RETURN;
    END

    UPDATE coord.tasks
    SET status = 'claimed', claimed_by = @station, lease_expires_at = DATEADD(SECOND, @lease_seconds, @now)
    WHERE task_id = @task_id
      AND stopped = 0
      AND (status = 'available' OR (status = 'claimed' AND lease_expires_at < @now));
    SET @rows = @@ROWCOUNT;
    SET @ok = CASE WHEN @rows = 1 THEN 1 ELSE 0 END;

    IF @ok = 1 AND @before = 'claimed'
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
        VALUES (@task_id, ISNULL(@prev_by, N'unknown'), 'lease_expired', 'claimed', 'available',
                CONCAT(N'lease expired at ', CONVERT(NVARCHAR(30), @prev_exp, 126), N'; taken over by ', @station));

    INSERT coord.claims (task_id, station, succeeded) VALUES (@task_id, @station, @ok);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, @station,
            CASE WHEN @ok = 1 THEN 'claim' ELSE 'claim_denied' END,
            @before,
            CASE WHEN @ok = 1 THEN 'claimed' ELSE @before END);

    COMMIT;
    SELECT @ok AS claimed, CASE WHEN @ok = 1 THEN N'ok' ELSE N'not_available' END AS reason;
END;
GO
