-- Task creation (administrator only).
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 03_seed_task.sql

USE $(DbName);
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO

CREATE OR ALTER PROCEDURE coord.seed_task
    @task_id NVARCHAR(128),
    @parent_task_id NVARCHAR(128) = NULL,
    @requires_approval_id NVARCHAR(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
    INSERT coord.tasks (task_id, idempotency_key, parent_task_id, requires_approval_id)
    VALUES (@task_id, CONCAT(N'seed-', @task_id), @parent_task_id, @requires_approval_id);
    INSERT coord.audit_log (task_id, actor, action, state_before, state_after)
    VALUES (@task_id, N'seed', 'seed', NULL, 'available');
    COMMIT;
END;
GO

-- coord_client has EXECUTE on the whole schema, so a plain REVOKE on the object would not
-- remove the inherited permission. DENY on the object overrides the schema grant.
DENY EXECUTE ON OBJECT::coord.seed_task TO [coord_client];
GO
