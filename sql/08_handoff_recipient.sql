-- Only the station a handoff is addressed to can read it.
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 08_handoff_recipient.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
-- Replaces read_handoff from 02_coordinator.sql. Any other reader gets no rows, the same
-- answer as for an ID that does not exist, so the ID alone reveals nothing. The refusal is
-- audited, and it does not mark the handoff as read.
CREATE OR ALTER PROCEDURE coord.read_handoff @handoff_id BIGINT, @reader NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @task_id NVARCHAR(128);
    DECLARE @to NVARCHAR(128);
    DECLARE @allowed BIT = 0;

    BEGIN TRAN;
    SELECT @task_id = task_id, @to = to_station
    FROM coord.handoffs WITH (UPDLOCK, HOLDLOCK)
    WHERE handoff_id = @handoff_id;

    IF @to IS NOT NULL AND @to = @reader
    BEGIN
        SET @allowed = 1;
        UPDATE coord.handoffs SET read_at = COALESCE(read_at, SYSDATETIME()) WHERE handoff_id = @handoff_id;
    END

    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (ISNULL(@task_id, N'unknown'), @reader,
            CASE WHEN @allowed = 1 THEN 'handoff_read' ELSE 'handoff_read_denied' END,
            NULL, CAST(@handoff_id AS NVARCHAR(40)));
    COMMIT;

    IF @allowed = 1
        SELECT handoff_id, task_id, from_station, to_station, payload, read_at
        FROM coord.handoffs WHERE handoff_id = @handoff_id;
END;
GO
