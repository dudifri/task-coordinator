# Task Coordinator for AI agents

A small coordinator that lets several agents, on several machines, share a queue of tasks
without doing the same work twice and without acting before a human approves.

**Status: work in progress.** The SQL Server core is adapted from a private working project.
The .NET API, automated tests and Docker setup are not written yet.

## What it does

| Capability | How |
| --- | --- |
| One winner per task | Atomic claim in a transaction with row locks |
| Recovery from a stuck agent | Time-limited lease; an expired task can be claimed again |
| Human approval gate | A task that requires approval cannot be claimed without it |
| Targeted stop and resume | Applies to a task and everything that depends on it |
| Traceability | Audit log of state changes, with timeline views |
| Handoffs | One agent leaves a result, the next reads it by ID |

## Design

```mermaid
flowchart LR
    A1[Agent on machine 1] --> API
    A2[Agent on machine 2] --> API
    H[Human owner] -->|approve, stop, resume| API
    API["API, C# / ASP.NET Core (planned)"] --> DB[(SQL Server: tables and stored procedures)]
```

The rules live in the database, so every client is bound by them.

## Roadmap

1. SQL core (in `sql/`). To be verified on a clean database from this repository.
2. ASP.NET Core Web API over the stored procedures.
3. Automated tests, including concurrent claims (xUnit).
4. Docker Compose: API and SQL Server start with one command.
5. Authentication, so a caller cannot name itself as any station.

## Known limitations

- The station name is a parameter; the database does not yet tie it to the login.
- Orchestration of the agents themselves is manual; this project only coordinates tasks.

## Setup

Run the scripts in `sql/` in numeric order with `sqlcmd`. Each file's header shows the command.
