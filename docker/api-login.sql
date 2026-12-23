-- The API's own login: it may run the coordinator procedures and nothing else.
-- $(ApiPassword) is taken from the environment by sqlcmd.
USE [master];
GO
IF SUSER_ID(N'coord_api') IS NULL
    CREATE LOGIN coord_api WITH PASSWORD = N'$(ApiPassword)';
ELSE
    ALTER LOGIN coord_api WITH PASSWORD = N'$(ApiPassword)';
GO
USE [$(DbName)];
GO
IF USER_ID(N'coord_api') IS NULL
    CREATE USER coord_api FOR LOGIN coord_api;
GRANT EXECUTE ON SCHEMA::coord TO coord_api;
GO
