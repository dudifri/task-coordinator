-- Priority-based "next task" and lease heartbeat.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 06_scheduling.sql

USE [$(DbName)];
GO
IF COL_LENGTH('coord.tasks', 'priority') IS NULL
    ALTER TABLE coord.tasks ADD priority INT NOT NULL CONSTRAINT df_tasks_priority DEFAULT 0;
GO

-- Claim the highest-priority task that is ready: not stopped, free or expired,
-- parent (if any) done, and approved if it requires approval.
-- READPAST lets concurrent callers skip rows another caller has locked.
CREATE OR ALTER PROCEDURE coord.next_task
    @station NVARCHAR(128),
    @lease_seconds INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @lease_seconds IS NULL OR @lease_seconds <= 0 THROW 50001, 'lease_seconds must be positive.', 1;

    DECLARE @now DATETIME2 = SYSDATETIME();
    DECLARE @id NVARCHAR(64), @before NVARCHAR(20), @prev NVARCHAR(64);

    BEGIN TRAN;
    SELECT TOP (1) @id = t.task_id, @before = t.status, @prev = t.claimed_by
    FROM coord.tasks t WITH (UPDLOCK, READPAST, ROWLOCK)
    WHERE t.stopped = 0
      AND (t.status = 'available' OR (t.status = 'claimed' AND t.lease_expires_at < @now))
      AND (t.parent_task_id IS NULL OR EXISTS
            (SELECT 1 FROM coord.tasks p WITH (READCOMMITTEDLOCK)
             WHERE p.task_id = t.parent_task_id AND p.status = 'done'))
      AND (t.requires_approval_id IS NULL OR EXISTS
            (SELECT 1 FROM coord.approvals a
             WHERE a.action_id = t.requires_approval_id AND a.revoked_at IS NULL))
    ORDER BY t.priority DESC, t.task_id;

    IF @id IS NOT NULL
    BEGIN
        UPDATE coord.tasks
        SET status = 'claimed', claimed_by = @station,
            lease_expires_at = DATEADD(SECOND, @lease_seconds, @now)
        WHERE task_id = @id;

        IF @before = 'claimed'
            INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
            VALUES (@id, ISNULL(@prev, N'unknown'), 'lease_expired', 'claimed', 'available');

        INSERT coord.claims (task_id, station, succeeded) VALUES (@id, @station, 1);
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
        VALUES (@id, @station, 'claim', @before, 'claimed');
    END
    COMMIT;
    SELECT @id AS task_id;
END;
GO

-- Extend a lease that is still valid and held by the caller.
CREATE OR ALTER PROCEDURE coord.heartbeat
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @lease_seconds INT
AS
BEGIN
    SET NOCOUNT ON;
    IF @lease_seconds IS NULL OR @lease_seconds <= 0 THROW 50001, 'lease_seconds must be positive.', 1;

    UPDATE coord.tasks
    SET lease_expires_at = DATEADD(SECOND, @lease_seconds, SYSDATETIME())
    WHERE task_id = @task_id AND status = 'claimed' AND claimed_by = @station
      AND stopped = 0 AND lease_expires_at >= SYSDATETIME();
    SELECT CAST(@@ROWCOUNT AS BIT) AS extended;
END;
GO

-- seed_task with a priority (the deny from 03 stays in place).
CREATE OR ALTER PROCEDURE coord.seed_task
    @task_id NVARCHAR(128),
    @parent_task_id NVARCHAR(128) = NULL,
    @requires_approval_id NVARCHAR(128) = NULL,
    @priority INT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    INSERT coord.tasks (task_id, idempotency_key, parent_task_id, requires_approval_id, priority)
    VALUES (@task_id, CONCAT(N'seed-', @task_id), @parent_task_id, @requires_approval_id, @priority);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, N'seed', 'seed', NULL, 'available');
    COMMIT;
END;
GO
