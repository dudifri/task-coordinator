-- Deny approval procedures to the client role.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 05_permissions.sql

USE [$(DbName)];
GO
IF DB_NAME() <> N'$(DbName)' THROW 50000, 'Wrong database. Stop.', 1;
GO
DENY EXECUTE ON OBJECT::coord.grant_approval  TO coord_client;
DENY EXECUTE ON OBJECT::coord.revoke_approval TO coord_client;
GO
