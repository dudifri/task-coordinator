-- Claim token: every claim gets a new token, and only the current token can extend, complete
-- or release the task. The station name alone is not enough: workers may share an API key, and
-- one whose lease expired must not act on a task that was claimed again.
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 11_claim_token.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
IF COL_LENGTH('coord.tasks', 'claim_token') IS NULL
    ALTER TABLE coord.tasks ADD claim_token UNIQUEIDENTIFIER NULL;
GO

-- claim_task and next_task: as in 09_retry_limit.sql, plus a new token for each claim.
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
    DECLARE @token UNIQUEIDENTIFIER = NEWID();

    BEGIN TRAN;

    SELECT @req = requires_approval_id, @before = status, @prev_by = claimed_by, @prev_exp = lease_expires_at,
           @attempts = attempts, @max = max_attempts, @stopped = stopped
    FROM coord.tasks WITH (UPDLOCK, HOLDLOCK)
    WHERE task_id = @task_id;

    IF @before IS NULL
    BEGIN
        COMMIT;
        SELECT CAST(0 AS BIT) AS claimed, N'unknown_task' AS reason, CAST(NULL AS UNIQUEIDENTIFIER) AS claim_token;
        RETURN;
    END

    IF @req IS NOT NULL AND NOT EXISTS (SELECT 1 FROM coord.approvals WHERE action_id = @req AND revoked_at IS NULL)
    BEGIN
        INSERT coord.claims (task_id, station, succeeded) VALUES (@task_id, @station, 0);
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
        VALUES (@task_id, @station, 'claim_denied', @before, @before);
        COMMIT;
        SELECT CAST(0 AS BIT) AS claimed, N'approval_missing' AS reason, CAST(NULL AS UNIQUEIDENTIFIER) AS claim_token;
        RETURN;
    END

    UPDATE coord.tasks
    SET status = 'claimed', claimed_by = @station, lease_expires_at = DATEADD(SECOND, @lease_seconds, @now),
        attempts = attempts + 1, claim_token = @token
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
    SELECT @ok AS claimed, @reason AS reason, CASE WHEN @ok = 1 THEN @token END AS claim_token;
END;
GO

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
    DECLARE @token UNIQUEIDENTIFIER = NEWID();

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
            attempts = attempts + 1, claim_token = @token
        WHERE task_id = @id;

        IF @before = 'claimed'
            INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
            VALUES (@id, ISNULL(@prev, N'unknown'), 'lease_expired', 'claimed', 'available');

        INSERT coord.claims (task_id, station, succeeded) VALUES (@id, @station, 1);
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
        VALUES (@id, @station, 'claim', @before, 'claimed');
    END
    COMMIT;
    SELECT @id AS task_id, CASE WHEN @id IS NOT NULL THEN @token END AS claim_token;
END;
GO

-- heartbeat (06), complete_task (02) and release_task (09): the caller must hold the current token.
CREATE OR ALTER PROCEDURE coord.heartbeat
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @lease_seconds INT,
    @claim_token UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;
    IF @lease_seconds IS NULL OR @lease_seconds <= 0 THROW 50001, 'lease_seconds must be positive.', 1;

    UPDATE coord.tasks
    SET lease_expires_at = DATEADD(SECOND, @lease_seconds, SYSDATETIME())
    WHERE task_id = @task_id AND status = 'claimed' AND claimed_by = @station AND claim_token = @claim_token
      AND stopped = 0 AND lease_expires_at >= SYSDATETIME();
    SELECT CAST(@@ROWCOUNT AS BIT) AS extended;
END;
GO

CREATE OR ALTER PROCEDURE coord.complete_task
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @claim_token UNIQUEIDENTIFIER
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
      AND claim_token = @claim_token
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

CREATE OR ALTER PROCEDURE coord.release_task
    @task_id NVARCHAR(128),
    @station NVARCHAR(128),
    @reason NVARCHAR(400),
    @claim_token UNIQUEIDENTIFIER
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
    WHERE task_id = @task_id AND status = 'claimed' AND claimed_by = @station
      AND claim_token = @claim_token;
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
