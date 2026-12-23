#!/bin/bash
# Creates the database from sql/ on first start, and the login the API uses.
set -euo pipefail

DB=TaskCoordinator
# The sa password is read from SQLCMDPASSWORD. -I matches the settings of the .NET client.
run() { /opt/mssql-tools18/bin/sqlcmd -C -I -b -S db -U sa -v DbName="$DB" "$@"; }

# "ready" is marked only after every script succeeded.
state=$(run -h -1 -W -Q "SET NOCOUNT ON;
IF DB_ID(N'$DB') IS NULL SELECT 'missing'
ELSE IF EXISTS (SELECT 1 FROM [$DB].sys.extended_properties WHERE class = 0 AND name = N'schema_ready') SELECT 'ready'
ELSE SELECT 'partial'")

case "$state" in
  ready) echo "Database already set up." ;;
  missing)
    for script in /sql/*.sql; do
      echo "Running $script"
      run -i "$script"
    done
    run -Q "USE [$DB]; EXEC sys.sp_addextendedproperty @name = N'schema_ready', @value = 1;"
    ;;
  *)
    echo "The database is only partly set up. Remove it with 'docker compose down -v' and start again." >&2
    exit 1
    ;;
esac

# The password is passed as a sqlcmd variable from the environment, not on the command line.
export ApiPassword="$API_DB_PASSWORD"
run -i /docker/api-login.sql
echo "Database is ready."
