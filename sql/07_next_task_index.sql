-- Index in the order next_task reads tasks.
-- Run: sqlcmd -S localhost -E -I -b -v DbName=TaskCoordinator -i 07_next_task_index.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
-- Without it, SQL Server reads and locks every candidate task in order to sort them, and
-- concurrent callers, which skip locked rows (READPAST), find nothing.
CREATE INDEX ix_tasks_next ON coord.tasks (priority DESC, task_id)
    INCLUDE (status, stopped, lease_expires_at, parent_task_id, requires_approval_id, claimed_by);
GO
