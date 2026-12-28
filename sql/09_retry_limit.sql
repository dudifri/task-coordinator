-- Retry limit: a task can be claimed a limited number of times (default 3, 1 to 10).
-- A claim is an attempt. When the attempts are used up and the last one is released or its
-- lease expires, the task is "failed": it is no longer offered, and only the owner can give it
-- a fresh set of attempts (coord.retry_task).
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 09_retry_limit.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
IF COL_LENGTH('coord.tasks', 'attempts') IS NULL
    ALTER TABLE coord.tasks ADD attempts INT NOT NULL CONSTRAINT df_tasks_attempts DEFAULT 0;
IF COL_LENGTH('coord.tasks', 'max_attempts') IS NULL
    ALTER TABLE coord.tasks ADD max_attempts INT NOT NULL CONSTRAINT df_tasks_max_attempts DEFAULT 3;
GO
IF OBJECT_ID(N'coord.ck_tasks_max_attempts') IS NULL
    ALTER TABLE coord.tasks ADD CONSTRAINT ck_tasks_max_attempts CHECK (max_attempts BETWEEN 1 AND 10);
GO

-- The index next_task reads in (07) now also carries the attempt columns.
CREATE INDEX ix_tasks_next ON coord.tasks (priority DESC, task_id)
    INCLUDE (status, stopped, lease_expires_at, parent_task_id, requires_approval_id, claimed_by, attempts, max_attempts)
    WITH (DROP_EXISTING = ON);
GO

-- seed_task with an optional attempt limit (the deny from 03 stays in place).
CREATE OR ALTER PROCEDURE coord.seed_task
    @task_id NVARCHAR(128),
    @parent_task_id NVARCHAR(128) = NULL,
    @requires_approval_id NVARCHAR(128) = NULL,
    @priority INT = 0,
    @max_attempts INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @max_attempts IS NOT NULL AND @max_attempts NOT BETWEEN 1 AND 10
        THROW 50013, 'max_attempts must be between 1 and 10.', 1;
    BEGIN TRAN;
    INSERT coord.tasks (task_id, idempotency_key, parent_task_id, requires_approval_id, priority, max_attempts)
    VALUES (@task_id, CONCAT(N'seed-', @task_id), @parent_task_id, @requires_approval_id, @priority,
            ISNULL(@max_attempts, 3));
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, N'seed', 'seed', NULL, 'available');
    COMMIT;
END;
GO

-- claim_task: as in 04_timeline_and_recovery.sql, plus the attempt limit.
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
    DECLARE @attempts INT, @max INT, @stopped BIT;
    DECLARE @rows INT = 0;
    DECLARE @reason NVARCHAR(40);

    BEGIN TRAN;

    SELECT @req = requires_approval_id, @before = status, @prev_by = claimed_by, @prev_exp = lease_expires_at,
           @attempts = attempts, @max = max_attempts, @stopped = stopped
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
    SET status = 'claimed', claimed_by = @station, lease_expires_at = DATEADD(SECOND, @lease_seconds, @now),
        attempts = attempts + 1
    WHERE task_id = @task_id
      AND stopped = 0
      AND attempts < max_attempts
      AND (status = 'available' OR (status = 'claimed' AND lease_expires_at < @now));
    SET @rows = @@ROWCOUNT;
    SET @ok = CASE WHEN @rows = 1 THEN 1 ELSE 0 END;

    -- Out of attempts, and nobody holds a valid lease: say so instead of "not available".
    SET @reason = CASE
        WHEN @ok = 1 THEN N'ok'
        WHEN @stopped = 0 AND @attempts >= @max AND @before IN ('available', 'failed')
             THEN N'attempts_exhausted'
        WHEN @stopped = 0 AND @attempts >= @max AND @before = 'claimed' AND @prev_exp < @now
             THEN N'attempts_exhausted'
        ELSE N'not_available' END;

    IF @ok = 1 AND @before = 'claimed'
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
        VALUES (@task_id, ISNULL(@prev_by, N'unknown'), 'lease_expired', 'claimed', 'available',
                CONCAT(N'lease expired at ', CONVERT(NVARCHAR(30), @prev_exp, 126), N'; taken over by ', @station));

    INSERT coord.claims (task_id, station, succeeded) VALUES (@task_id, @station, @ok);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
    VALUES (@task_id, @station,
            CASE WHEN @ok = 1 THEN 'claim' ELSE 'claim_denied' END,
            @before,
            CASE WHEN @ok = 1 THEN 'claimed' ELSE @before END,
            CASE WHEN @reason = N'attempts_exhausted' THEN @reason END);

    COMMIT;
    SELECT @ok AS claimed, @reason AS reason;
END;
GO

-- next_task: as in 06_scheduling.sql, plus the attempt limit.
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
      AND t.attempts < t.max_attempts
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
            lease_expires_at = DATEADD(SECOND, @lease_seconds, @now),
            attempts = attempts + 1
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

-- release_task: as in 04_timeline_and_recovery.sql. Releasing the last attempt fails the task.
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
    DECLARE @after NVARCHAR(40);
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
    SET status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'available' END,
        claimed_by = NULL, lease_expires_at = NULL
    WHERE task_id = @task_id AND status = 'claimed' AND claimed_by = @station;
    SET @rows = @@ROWCOUNT;
    SELECT @after = status FROM coord.tasks WHERE task_id = @task_id;

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
    VALUES (@task_id, @station,
            CASE WHEN @rows = 1 THEN 'release' ELSE 'release_denied' END,
            @before,
            CASE WHEN @rows = 1 THEN @after ELSE @before END,
            @reason);
    COMMIT;
    SELECT CAST(@rows AS BIT) AS released, CASE WHEN @rows = 1 THEN N'ok' ELSE N'not_held_by_station' END AS reason;
END;
GO

-- Owner only (enforced by the API; the client role is denied below): give a failed task a fresh
-- set of attempts. Refuses a task that is not failed, so a running attempt is never hidden.
CREATE OR ALTER PROCEDURE coord.retry_task
    @task_id NVARCHAR(128),
    @reason NVARCHAR(400),
    @actor NVARCHAR(128) = N'owner'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @reason IS NULL OR LEN(LTRIM(RTRIM(@reason))) = 0 THROW 50014, 'reason is required.', 1;

    DECLARE @rows INT = 0;
    BEGIN TRAN;
    UPDATE coord.tasks
    SET attempts = 0, status = 'available', claimed_by = NULL, lease_expires_at = NULL
    WHERE task_id = @task_id
      AND attempts >= max_attempts
      AND (status = 'failed' OR (status = 'claimed' AND lease_expires_at < SYSDATETIME()));
    SET @rows = @@ROWCOUNT;

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
    VALUES (@task_id, @actor, CASE WHEN @rows = 1 THEN 'retry' ELSE 'retry_denied' END,
            CASE WHEN @rows = 1 THEN 'failed' END, CASE WHEN @rows = 1 THEN 'available' END, @reason);
    COMMIT;
    SELECT CAST(@rows AS BIT) AS retried;
END;
GO
DENY EXECUTE ON OBJECT::coord.retry_task TO coord_client;
GO

-- task_state: a claimed task with an expired lease and no attempts left shows as failed.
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
         WHEN t.status = 'claimed' AND t.lease_expires_at < SYSDATETIME() AND t.attempts >= t.max_attempts THEN N'failed'
         WHEN t.status = 'claimed' AND t.lease_expires_at < SYSDATETIME() THEN N'lease_expired'
         ELSE t.status END AS effective_state,
    t.completion_count,
    t.attempts,
    t.max_attempts
FROM coord.tasks t;
GO
