-- Atomic claim with lease and approval gate, completion, approvals, stop, handoffs.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 02_coordinator.sql

USE $(DbName);
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO

-- 1. Atomic claim with lease expiry and approval gate (criteria 1, 2, 3, 5).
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
    DECLARE @rows INT = 0;

    BEGIN TRAN;

    SELECT @req = requires_approval_id, @before = status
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

-- 2. Complete a task held under a valid lease (criterion 2: completion count).
CREATE OR ALTER PROCEDURE coord.complete_task
    @task_id NVARCHAR(128),
    @station NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @now DATETIME2 = SYSDATETIME();
    DECLARE @rows INT;

    BEGIN TRAN;
    UPDATE coord.tasks
    SET status = 'done', completed_at = @now, completion_count = completion_count + 1
    WHERE task_id = @task_id
      AND status = 'claimed'
      AND claimed_by = @station
      AND stopped = 0
      AND lease_expires_at >= @now;
    SET @rows = @@ROWCOUNT;

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, @station, CASE WHEN @rows = 1 THEN 'complete' ELSE 'complete_denied' END,
            'claimed', CASE WHEN @rows = 1 THEN 'done' ELSE 'claimed' END);
    COMMIT;
    SELECT CAST(@rows AS INT) AS completed;
END;
GO

-- 3. Approval: grant and revoke (criterion 3 test controls).
CREATE OR ALTER PROCEDURE coord.grant_approval @action_id NVARCHAR(128), @actor NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    INSERT coord.approvals (approval_id, action_id, approved_at, revoked_at)
    VALUES (CONVERT(NVARCHAR(128), NEWID()), @action_id, SYSDATETIME(), NULL);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@action_id, @actor, 'approval_grant', NULL, 'approved');
    COMMIT;
END;
GO

CREATE OR ALTER PROCEDURE coord.revoke_approval @action_id NVARCHAR(128), @actor NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    UPDATE coord.approvals SET revoked_at = SYSDATETIME() WHERE action_id = @action_id AND revoked_at IS NULL;
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@action_id, @actor, 'approval_revoke', 'approved', 'revoked');
    COMMIT;
END;
GO

-- 4. Approval check that also logs every attempt, allowed or not (criteria 3, 5).
CREATE OR ALTER PROCEDURE coord.check_approval @action_id NVARCHAR(128), @actor NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @approved BIT = CASE WHEN EXISTS (SELECT 1 FROM coord.approvals WHERE action_id = @action_id AND revoked_at IS NULL) THEN 1 ELSE 0 END;
    BEGIN TRAN;
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@action_id, @actor, CASE WHEN @approved = 1 THEN 'action_allowed' ELSE 'action_blocked' END, NULL, NULL);
    COMMIT;
    SELECT @approved AS approved;
END;
GO

-- 5. Targeted stop: parent and its dependents only; every stop is audited (criteria 4, 5).
CREATE OR ALTER PROCEDURE coord.stop_task @task_id NVARCHAR(128), @reason NVARCHAR(400)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @stopped TABLE (task_id NVARCHAR(128) PRIMARY KEY);
    BEGIN TRAN;
    WITH tree AS (
        SELECT task_id FROM coord.tasks WHERE task_id = @task_id
        UNION ALL
        SELECT t.task_id FROM coord.tasks t JOIN tree ON t.parent_task_id = tree.task_id
    )
    UPDATE t SET stopped = 1
    OUTPUT inserted.task_id INTO @stopped (task_id)
    FROM coord.tasks t
    WHERE t.task_id IN (SELECT task_id FROM tree) AND t.stopped = 0;

    INSERT coord.stops (task_id, reason) VALUES (@task_id, @reason);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    SELECT s.task_id, N'coordinator', 'stop', 'active', 'stopped'
    FROM @stopped s;
    COMMIT;
    SELECT task_id FROM @stopped;
END;
GO

-- 6. Handoff create and read-by-ID, both audited (criterion 6).
CREATE OR ALTER PROCEDURE coord.create_handoff
    @task_id NVARCHAR(128), @from_station NVARCHAR(128), @to_station NVARCHAR(128), @payload NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @id BIGINT;
    BEGIN TRAN;
    INSERT coord.handoffs (task_id, from_station, to_station, payload) VALUES (@task_id, @from_station, @to_station, @payload);
    SET @id = SCOPE_IDENTITY();
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, @from_station, 'handoff_create', NULL, CAST(@id AS NVARCHAR(40)));
    COMMIT;
    SELECT @id AS handoff_id;
END;
GO

CREATE OR ALTER PROCEDURE coord.read_handoff @handoff_id BIGINT, @reader NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @task_id NVARCHAR(128);
    DECLARE @h TABLE (task_id NVARCHAR(128));
    BEGIN TRAN;
    UPDATE coord.handoffs SET read_at = COALESCE(read_at, SYSDATETIME())
    OUTPUT inserted.task_id INTO @h (task_id)
    WHERE handoff_id = @handoff_id;
    SELECT @task_id = task_id FROM @h;
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (ISNULL(@task_id, N'unknown'), @reader, 'handoff_read', NULL, CAST(@handoff_id AS NVARCHAR(40)));
    COMMIT;
    SELECT handoff_id, task_id, from_station, to_station, payload, read_at
    FROM coord.handoffs WHERE handoff_id = @handoff_id;
END;
GO
