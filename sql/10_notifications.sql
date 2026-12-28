-- Notifications for the owner, kept in a table (an "outbox") that the API sends from.
-- A row is written in the same transaction as the change that causes it, so a notification is never
-- lost when the webhook is down. The API takes due rows, posts them, and marks them sent, or
-- reschedules them, or gives up after a limit.
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 10_notifications.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
CREATE TABLE coord.notifications (
    notification_id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    created_at      DATETIME2     NOT NULL DEFAULT SYSDATETIME(),
    event           NVARCHAR(40)  NOT NULL,
    task_id         NVARCHAR(64)  NOT NULL,
    approval_id     NVARCHAR(64)  NULL,
    attempts        INT           NOT NULL DEFAULT 0,
    next_attempt_at DATETIME2     NOT NULL DEFAULT SYSDATETIME(),
    sent_at         DATETIME2     NULL,
    gave_up_at      DATETIME2     NULL,
    last_error      NVARCHAR(200) NULL   -- a status code or an exception type, never the URL or a response body
);
CREATE INDEX ix_notifications_due ON coord.notifications (next_attempt_at)
    WHERE sent_at IS NULL AND gave_up_at IS NULL;
GO

-- seed_task as in 09_retry_limit.sql, plus: a task that needs an approval nobody has granted yet
-- queues an 'approval_needed' notification.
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
    IF @requires_approval_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM coord.approvals WHERE action_id = @requires_approval_id AND revoked_at IS NULL)
        INSERT coord.notifications (event, task_id, approval_id)
        VALUES ('approval_needed', @task_id, @requires_approval_id);
    COMMIT;
END;
GO

-- Take one notification that is due. Several API instances can call this at once: each gets a
-- different row (READPAST). The row is pushed back by @hold_seconds, so a sender that dies after
-- taking it does not lose it. Rows that used up their attempts without a result are given up.
CREATE OR ALTER PROCEDURE coord.take_notification
    @max_attempts INT,
    @hold_seconds INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @now DATETIME2 = SYSDATETIME();
    DECLARE @taken TABLE (notification_id BIGINT, event NVARCHAR(40), task_id NVARCHAR(64),
                          approval_id NVARCHAR(64), created_at DATETIME2, attempts INT);

    BEGIN TRAN;
    UPDATE coord.notifications SET gave_up_at = @now
    WHERE sent_at IS NULL AND gave_up_at IS NULL AND attempts >= @max_attempts AND next_attempt_at <= @now;

    UPDATE n
    SET attempts = n.attempts + 1, next_attempt_at = DATEADD(SECOND, @hold_seconds, @now)
    OUTPUT inserted.notification_id, inserted.event, inserted.task_id, inserted.approval_id,
           inserted.created_at, inserted.attempts
    INTO @taken
    FROM coord.notifications n
    WHERE n.notification_id = (
        SELECT TOP (1) c.notification_id
        FROM coord.notifications c WITH (UPDLOCK, READPAST, ROWLOCK)
        WHERE c.sent_at IS NULL AND c.gave_up_at IS NULL AND c.next_attempt_at <= @now
        ORDER BY c.next_attempt_at, c.notification_id);
    COMMIT;
    SELECT notification_id, event, task_id, approval_id, created_at, attempts FROM @taken;
END;
GO

CREATE OR ALTER PROCEDURE coord.mark_notification_sent @notification_id BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE coord.notifications SET sent_at = SYSDATETIME(), last_error = NULL
    WHERE notification_id = @notification_id AND sent_at IS NULL;
END;
GO

-- A failed send: try again after @retry_in_seconds, or give up when the attempts are used up.
CREATE OR ALTER PROCEDURE coord.mark_notification_failed
    @notification_id BIGINT,
    @error NVARCHAR(200),
    @retry_in_seconds INT,
    @max_attempts INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @task NVARCHAR(64);
    DECLARE @gave_up BIT = 0;
    BEGIN TRAN;
    UPDATE coord.notifications
    SET last_error = @error,
        gave_up_at = CASE WHEN attempts >= @max_attempts THEN SYSDATETIME() END,
        next_attempt_at = DATEADD(SECOND, @retry_in_seconds, SYSDATETIME())
    WHERE notification_id = @notification_id AND sent_at IS NULL AND gave_up_at IS NULL;
    SELECT @task = task_id, @gave_up = CASE WHEN gave_up_at IS NULL THEN 0 ELSE 1 END
    FROM coord.notifications WHERE notification_id = @notification_id;
    IF @gave_up = 1
        INSERT coord.audit_log (task_id, actor, action, state_before, state_after, reason)
        VALUES (@task, N'notifier', 'notification_gave_up', NULL, NULL, @error);
    COMMIT;
END;
GO

-- The API's own procedures: not for the client role.
DENY EXECUTE ON OBJECT::coord.take_notification        TO coord_client;
DENY EXECUTE ON OBJECT::coord.mark_notification_sent   TO coord_client;
DENY EXECUTE ON OBJECT::coord.mark_notification_failed TO coord_client;
GO
