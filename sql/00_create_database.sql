-- Create the database once.
-- Run: sqlcmd -S localhost -E -b -v DbName=TaskCoordinator -i 00_create_database.sql

CREATE DATABASE [$(DbName)];
GO
