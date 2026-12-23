-- Schema, tables and the client role.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 01_schema.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
CREATE SCHEMA coord;
GO

CREATE TABLE coord.tasks (
    task_id              NVARCHAR(64)  NOT NULL PRIMARY KEY,
    status               NVARCHAR(20)  NOT NULL DEFAULT 'available',
    claimed_by           NVARCHAR(64)  NULL,
    lease_expires_at     DATETIME2     NULL,
    idempotency_key      NVARCHAR(128) NULL UNIQUE,
    completed_at         DATETIME2     NULL,
    completion_count     INT           NOT NULL DEFAULT 0,
    requires_approval_id NVARCHAR(64)  NULL,
    parent_task_id       NVARCHAR(64)  NULL,
    stopped              BIT           NOT NULL DEFAULT 0
);
CREATE TABLE coord.claims (
    claim_id     BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    task_id      NVARCHAR(64) NOT NULL,
    station      NVARCHAR(64) NOT NULL,
    attempted_at DATETIME2    NOT NULL DEFAULT SYSDATETIME(),
    succeeded    BIT          NOT NULL
);
CREATE TABLE coord.approvals (
    approval_id NVARCHAR(64) NOT NULL PRIMARY KEY,
    action_id   NVARCHAR(64) NOT NULL,
    approved_at DATETIME2    NOT NULL DEFAULT SYSDATETIME(),
    revoked_at  DATETIME2    NULL
);
CREATE TABLE coord.audit_log (
    id           BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    task_id      NVARCHAR(64) NULL,
    actor        NVARCHAR(64) NOT NULL,
    action       NVARCHAR(40) NOT NULL,
    state_before NVARCHAR(20) NULL,
    state_after  NVARCHAR(20) NULL,
    at           DATETIME2    NOT NULL DEFAULT SYSDATETIME(),
    reason       NVARCHAR(400) NULL   -- informational only; no process reads it
);
CREATE TABLE coord.handoffs (
    handoff_id   BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    task_id      NVARCHAR(64) NOT NULL,
    from_station NVARCHAR(64) NOT NULL,
    to_station   NVARCHAR(64) NOT NULL,
    created_at   DATETIME2    NOT NULL DEFAULT SYSDATETIME(),
    read_at      DATETIME2    NULL,
    payload      NVARCHAR(MAX) NULL
);
CREATE TABLE coord.stops (
    stop_id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    task_id NVARCHAR(64)  NOT NULL,
    reason  NVARCHAR(200) NOT NULL,
    at      DATETIME2     NOT NULL DEFAULT SYSDATETIME()
);
GO

-- Client role for the routine stations.
CREATE ROLE coord_client;
GRANT EXECUTE ON SCHEMA::coord TO coord_client;
GRANT SELECT  ON SCHEMA::coord TO coord_client;
GO
