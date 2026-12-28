# Task Coordinator for AI agents

A small coordinator that lets several agents, on several machines, share a queue of tasks
without doing the same work twice and without acting before a human approves.

**Status: work in progress.** SQL Server core, ASP.NET Core API, integration tests and a
Docker Compose setup.

## What it does

| Capability | How |
| --- | --- |
| One winner per task | Atomic claim in a transaction with row locks |
| Recovery from a stuck agent | Time-limited lease; an expired task can be claimed again |
| Human approval gate | A task that requires approval cannot be claimed without it |
| Targeted stop and resume | Applies to a task and everything that depends on it |
| Traceability | Audit log of state changes, with timeline views |
| Next task | Highest priority task that is approved and whose parent is done |
| Heartbeat | The holder of a task extends its lease |
| Retry limit | A task can be claimed 3 times by default (1 to 10); then it is "failed" and only the owner can retry it |
| Handoffs | One agent leaves a result for a named agent; only that agent reads it, by ID |

## Design

```mermaid
flowchart LR
    A1[Agent on machine 1] --> API
    A2[Agent on machine 2] --> API
    H[Human owner] -->|approve, stop, resume| API
    API["API, C# / ASP.NET Core"] --> DB[(SQL Server: tables and stored procedures)]
```

The rules live in the database, so every client is bound by them.

## Roadmap

1. Notify the owner when a task is waiting for approval.

## Known limitations

- API keys are read from configuration; there is no key rotation.
- Anyone with direct database access bypasses the API identity.
- Orchestration of the agents themselves is manual; this project only coordinates tasks.

## Run with Docker

Requires Docker with Compose, on an x86-64 machine (SQL Server has no ARM image).

1. Copy `.env.example` to `.env` and fill in the values.
2. `docker compose up`

This starts SQL Server, creates the database from `sql/`, and serves the API on
`http://127.0.0.1:8080`. Try it with `curl` (use the keys from your `.env`):

```sh
curl -X POST http://127.0.0.1:8080/tasks -H "X-Api-Key: <owner key>" \
  -H "Content-Type: application/json" -d '{"id":"first-task"}'
curl -X POST http://127.0.0.1:8080/tasks/next -H "X-Api-Key: <agent key>" \
  -H "Content-Type: application/json" -d '{"leaseSeconds":60}'
```

The data is kept between runs. `docker compose down -v` deletes it. SQL Server keeps the
`sa` password it was first started with, so delete the data if you change it. The setup does
not upgrade an existing database when the scripts in `sql/` change.

## Run without Docker

1. Create the database: run the scripts in `sql/` in numeric order with `sqlcmd`.
2. Set `ConnectionStrings__Coordinator`, and per client `Clients__0__Name`, `Clients__0__Key`
   and `Clients__0__Role` (`agent` or `owner`).
3. `dotnet run --project src/TaskCoordinator.Api`

Send the key in the `X-Api-Key` header. Tests need `COORDINATOR_TEST_SQL` set to a SQL Server
connection string that may create databases: `dotnet test tests/TaskCoordinator.Tests`
