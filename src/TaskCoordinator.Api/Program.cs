using Microsoft.Data.SqlClient;
using TaskCoordinator.Api;

var builder = WebApplication.CreateBuilder(args);
builder.Services.AddSingleton<ApiKeys>();
builder.Services.AddSingleton<Database>();
builder.Services.AddHttpContextAccessor();
// RemoveAllLoggers: the HTTP client would otherwise log every request address, and the webhook address
// is a secret (a chat service puts its token in the path).
builder.Services.AddHttpClient(NotificationSender.ClientName, c => c.Timeout = TimeSpan.FromSeconds(10))
    .RemoveAllLoggers();
builder.Services.AddHostedService<NotificationSender>();
var app = builder.Build();

// Every request needs a known API key; the caller's name and role come from it.
app.Use(async (http, next) =>
{
    var client = http.RequestServices.GetRequiredService<ApiKeys>().Find(http.Request.Headers[ApiKeys.Header]);
    if (client is null) { http.Response.StatusCode = StatusCodes.Status401Unauthorized; return; }
    http.Items[nameof(Client)] = client;

    // The machine the caller says it runs on, for the audit log only. Agents must say; the owner may.
    var station = http.Request.Headers[Database.StationHeader].ToString();
    if (station.Length > 0)
    {
        if (!System.Text.RegularExpressions.Regex.IsMatch(station, @"^[A-Za-z0-9_-]{1,64}\z"))
        {
            await BadRequest("invalid_station").ExecuteAsync(http);
            return;
        }
        http.Items[Database.StationHeader] = station;
    }
    else if (client.Role != "owner")
    {
        await BadRequest("station_required").ExecuteAsync(http);
        return;
    }
    try { await next(); }
    catch (SqlException e) when (e.Number is 2627 or 2601)
    {
        await Results.Conflict(new { error = "already_exists" }).ExecuteAsync(http);
    }
});

static Client Caller(HttpContext http) => (Client)http.Items[nameof(Client)]!;
static bool ValidId(string? id) => !string.IsNullOrWhiteSpace(id) && id.Length <= 64;
static bool ValidLease(int seconds) => seconds is > 0 and <= 86_400;
static IResult BadRequest(string error) => Results.BadRequest(new { error });

var owner = app.MapGroup("").AddEndpointFilter(async (context, next) =>
    Caller(context.HttpContext).Role == "owner" ? await next(context) : Results.StatusCode(403));

// ---- Agents ----
app.MapPost("/tasks/next", async (Lease body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidLease(body.LeaseSeconds)) return BadRequest("invalid_lease");
    var rows = await db.Call("coord.next_task", ct,
        ("@station", Caller(http).Name), ("@lease_seconds", body.LeaseSeconds));
    return rows[0]["task_id"] is string id
        ? Results.Ok(new { taskId = id, claimToken = rows[0]["claim_token"] })
        : Results.NoContent();
});

app.MapPost("/tasks/{id}/claim", async (string id, Lease body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || !ValidLease(body.LeaseSeconds)) return BadRequest("invalid_input");
    var row = (await db.Call("coord.claim_task", ct,
        ("@task_id", id), ("@station", Caller(http).Name), ("@lease_seconds", body.LeaseSeconds)))[0];
    return (bool)row["claimed"]!
        ? Results.Ok(new { claimed = true, reason = row["reason"], claimToken = row["claim_token"] })
        : Results.Conflict(new { claimed = false, reason = row["reason"] });
});

app.MapPost("/tasks/{id}/heartbeat", async (string id, Heartbeat body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || !ValidLease(body.LeaseSeconds)) return BadRequest("invalid_input");
    if (body.ClaimToken is not Guid token) return BadRequest("claim_token_required");
    var row = (await db.Call("coord.heartbeat", ct, ("@task_id", id),
        ("@station", Caller(http).Name), ("@lease_seconds", body.LeaseSeconds), ("@claim_token", token)))[0];
    return (bool)row["extended"]! ? Results.Ok() : Results.Conflict(new { error = "lease_not_held" });
});

app.MapPost("/tasks/{id}/complete", async (string id, Completion body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id)) return BadRequest("invalid_id");
    if (body.ClaimToken is not Guid token) return BadRequest("claim_token_required");
    var row = (await db.Call("coord.complete_task", ct,
        ("@task_id", id), ("@station", Caller(http).Name), ("@claim_token", token)))[0];
    return (int)row["completed"]! == 1 ? Results.Ok() : Results.Conflict(new { error = "lease_not_held" });
});

app.MapPost("/tasks/{id}/release", async (string id, Release body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || string.IsNullOrWhiteSpace(body.Text)) return BadRequest("invalid_input");
    if (body.ClaimToken is not Guid token) return BadRequest("claim_token_required");
    var row = (await db.Call("coord.release_task", ct,
        ("@task_id", id), ("@station", Caller(http).Name), ("@reason", body.Text), ("@claim_token", token)))[0];
    return (bool)row["released"]! ? Results.Ok() : Results.Conflict(row);
});

app.MapPost("/tasks/{id}/handoffs", async (string id, Handoff body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || !ValidId(body.To)) return BadRequest("invalid_input");
    var row = (await db.Call("coord.create_handoff", ct, ("@task_id", id),
        ("@from_station", Caller(http).Name), ("@to_station", body.To), ("@payload", body.Payload)))[0];
    return Results.Ok(new { handoffId = row["handoff_id"] });
});

app.MapGet("/handoffs/{handoffId:long}", async (long handoffId, HttpContext http, Database db, CancellationToken ct) =>
{
    var rows = await db.Call("coord.read_handoff", ct, ("@handoff_id", handoffId), ("@reader", Caller(http).Name));
    return rows.Count == 1 ? Results.Ok(rows[0]) : Results.NotFound();
});

// ---- Owner only ----
owner.MapPost("/tasks", async (NewTask body, Database db, CancellationToken ct) =>
{
    if (!ValidId(body.Id)) return BadRequest("invalid_id");
    if (body.MaxAttempts is < 1 or > 10) return BadRequest("invalid_max_attempts");
    await db.Call("coord.seed_task", ct, ("@task_id", body.Id), ("@parent_task_id", body.ParentId),
        ("@requires_approval_id", body.ApprovalId), ("@priority", body.Priority),
        ("@max_attempts", body.MaxAttempts));
    return Results.Created($"/tasks/{body.Id}", new { taskId = body.Id });
});

owner.MapPost("/approvals/{actionId}", async (string actionId, HttpContext http, Database db, CancellationToken ct) =>
{
    await db.Call("coord.grant_approval", ct, ("@action_id", actionId), ("@actor", Caller(http).Name));
    return Results.Ok();
});

owner.MapDelete("/approvals/{actionId}", async (string actionId, HttpContext http, Database db, CancellationToken ct) =>
{
    await db.Call("coord.revoke_approval", ct, ("@action_id", actionId), ("@actor", Caller(http).Name));
    return Results.Ok();
});

owner.MapPost("/tasks/{id}/stop", async (string id, Reason body, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || string.IsNullOrWhiteSpace(body.Text)) return BadRequest("invalid_input");
    var rows = await db.Call("coord.stop_task", ct, ("@task_id", id), ("@reason", body.Text));
    return Results.Ok(rows);
});

owner.MapPost("/tasks/{id}/resume", async (string id, Reason body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || string.IsNullOrWhiteSpace(body.Text)) return BadRequest("invalid_input");
    var rows = await db.Call("coord.resume_task", ct,
        ("@task_id", id), ("@reason", body.Text), ("@actor", Caller(http).Name));
    return Results.Ok(rows);
});

owner.MapPost("/tasks/{id}/retry", async (string id, Reason body, HttpContext http, Database db, CancellationToken ct) =>
{
    if (!ValidId(id) || string.IsNullOrWhiteSpace(body.Text)) return BadRequest("invalid_input");
    var row = (await db.Call("coord.retry_task", ct,
        ("@task_id", id), ("@reason", body.Text), ("@actor", Caller(http).Name)))[0];
    return (bool)row["retried"]! ? Results.Ok() : Results.Conflict(new { error = "task_not_failed" });
});

app.Run();

public sealed record Lease(int LeaseSeconds);
public sealed record Heartbeat(int LeaseSeconds, Guid? ClaimToken);
public sealed record Completion(Guid? ClaimToken);
public sealed record Release(string Text, Guid? ClaimToken);
public sealed record Reason(string Text);
public sealed record Handoff(string To, string? Payload);
public sealed record NewTask(string Id, string? ParentId, string? ApprovalId, int Priority = 0, int? MaxAttempts = null);
public partial class Program;
