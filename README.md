# Task Coordinator for AI agents

A small coordinator that lets several agents, on several machines, share a queue of tasks
without doing the same work twice and without acting before a human approves.

**Status: complete for its planned scope:** SQL Server core, ASP.NET Core API, integration tests, a Docker
Compose setup, CI, and owner notifications (a webhook, which works with Telegram). Possible future work: a
notification when a task fails, and email as a second notification channel.

**Licence: all rights reserved.** The code is published for reading only. It is not offered for use.
See [LICENSE](LICENSE).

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
| Claim token | Each claim gets a new token; heartbeat, complete and release need it, so a worker whose claim was replaced cannot act, even if it shares a key with the new holder |
| Retry limit | A task can be claimed 3 times by default (1 to 10); then it is "failed" and only the owner can retry it |
| Owner notifications | A task that waits for an approval is sent to the owner's webhook; delivery is retried and survives restarts |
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

1. Notify the owner when a task fails (the same outbox and sender; a new event).

## Claim tokens

`POST /tasks/next` and `POST /tasks/{id}/claim` return a `claimToken`. Keep it, and send it with every
later action on that task:

| Request | Body |
| --- | --- |
| `POST /tasks/{id}/heartbeat` | `{"leaseSeconds": 60, "claimToken": "..."}` |
| `POST /tasks/{id}/complete` | `{"claimToken": "..."}` |
| `POST /tasks/{id}/release` | `{"text": "why", "claimToken": "..."}` |

Without a token the answer is 400. With the token of an earlier claim it is 409, and the worker should
stop working on the task.

## Which machine did it

Every agent request must carry `X-Station: <name>` (up to 64 letters, digits, `-` and `_`): the name of the
machine the agent runs on. Without it the answer is 400. The owner may send it. The audit log keeps it in
`reported_station`, next to the key's name. It is what the client says about itself: good for tracing, not a proof of identity.

## Notifications

A task created with an approval nobody has granted yet queues an `approval_needed` message in the
`coord.notifications` table, in the same transaction. The API sends queued messages as a JSON `POST`
(`event`, `taskId`, `approvalId`, `createdAt`, `text`) to the address in `NOTIFY_WEBHOOK_URL`. If the
receiver is down, the API tries again after 10 s, 20 s, 40 s and so on (at most an hour apart), and gives up
after 8 attempts (an audit entry says so). Nothing is lost while the webhook is down or the API is restarted. The address is never written to the
logs (a test checks this).

Settings (environment variables, or the same names with `:` in a configuration file):
`Notifications__WebhookUrl`, `Notifications__PollSeconds` (5), `Notifications__RetryBaseSeconds` (10),
`Notifications__MaxAttempts` (8). With no URL, nothing is sent and messages wait in the table.

To use Telegram: create a bot with @BotFather, send the bot any message, read your chat number from
`https://api.telegram.org/bot<token>/getUpdates`, and set
`NOTIFY_WEBHOOK_URL=https://api.telegram.org/bot<token>/sendMessage?chat_id=<chat number>`.
Telegram reads `chat_id` from the address and `text` from the body, and ignores the other fields.

The webhook address is a secret. Put it in `.env` (which git ignores), like the database passwords and API
keys; never in a file that is committed. The same applies to the database connection string.

## Known limitations

- Notifications are delivered at least once: if the receiver gets a message but its answer is lost, the same
  message arrives again. Messages are not signed, so the receiver cannot prove who sent them.
- API keys are read from configuration; there is no key rotation.
- Anyone with direct database access bypasses the API identity.
- Orchestration of the agents themselves is manual; this project only coordinates tasks.

## Run with Docker

Requires Docker with Compose, on an x86-64 machine (SQL Server has no ARM image).

**In one step:** run `./start.ps1` in PowerShell (Windows PowerShell 5.1 or PowerShell 7). It checks that
Docker is running, creates `.env` with random passwords and API keys if there is none (an existing `.env` is
never changed), starts everything, and sends a real create / next / complete check. CI runs it on every change.

The first start downloads several GB of images: from a few minutes to half an hour, depending on the
connection. On a new Docker Desktop installation a "Welcome" window may ask you to sign in; the project ran
without signing in when tested.

**Or by hand:**

1. Copy `.env.example` to `.env` and fill in the values.
2. `docker compose up`

This starts SQL Server, creates the database from `sql/`, and serves the API on
`http://127.0.0.1:8080`. Try it with `curl` (use the keys from your `.env`):

```sh
curl -X POST http://127.0.0.1:8080/tasks -H "X-Api-Key: <owner key>" \
  -H "Content-Type: application/json" -d '{"id":"first-task"}'
curl -X POST http://127.0.0.1:8080/tasks/next -H "X-Api-Key: <agent key>" -H "X-Station: <machine name>" \
  -H "Content-Type: application/json" -d '{"leaseSeconds":60}'
```

The data is kept between runs. `docker compose down -v` deletes it. SQL Server keeps the
`sa` password it was first started with, so delete the data if you change it. The setup does
not upgrade an existing database when the scripts in `sql/` change: run the new scripts on it yourself
(with `sqlcmd`, as shown at the top of each file), or delete the data.

## Use from other machines

One coordinator runs on one machine, and the others send their requests to it, at
`http://<address of that machine>:8080`, with an API key. No setting is needed for this: with Docker Compose
the API listens on all addresses of its machine.

**Nothing is encrypted.** The API speaks plain HTTP, so API keys and task data cross the network as they are.
This is deliberate: the project is meant for a closed home network that does not need encryption.
**To use it beyond such a network you must add HTTPS first**, for example with a reverse proxy in front
of the API.

To limit where it listens, set `API_BIND` in `.env`: `127.0.0.1` for this machine only, or one network
address of this machine (it is then not reachable on `127.0.0.1`). The firewall of the machine may need to
allow the port.

## Look at the data

The database is published on `127.0.0.1,14330` (not 1433, which a locally installed SQL Server uses).
Connect with SSMS or `sqlcmd` as `sa`, with `SA_PASSWORD` from `.env`, and trust the server certificate.
`DB_PORT` and `DB_BIND` in `.env` change the address. `sa` can change anything, so keep it on this machine.

The containers restart by themselves (`restart: unless-stopped`), for example after a reboot once Docker
is running.

## Run without Docker

1. Create the database: run the scripts in `sql/` in numeric order with `sqlcmd`.
2. Set `ConnectionStrings__Coordinator`, and per client `Clients__0__Name`, `Clients__0__Key`
   and `Clients__0__Role` (`agent` or `owner`).
3. `dotnet run --project src/TaskCoordinator.Api`

Send the key in the `X-Api-Key` header. Tests need `COORDINATOR_TEST_SQL` set to a SQL Server
connection string that may create databases: `dotnet test tests/TaskCoordinator.Tests`
