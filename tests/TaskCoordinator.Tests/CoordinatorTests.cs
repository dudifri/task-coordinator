using System.Data;
using System.Net;
using System.Net.Http.Json;
using Microsoft.Data.SqlClient;

namespace TaskCoordinator.Tests;

// One database per test, so "next task" never sees another test's tasks.
public sealed class CoordinatorTests : IAsyncLifetime
{
    private readonly CoordinatorFixture _fixture = new();
    public Task InitializeAsync() => _fixture.InitializeAsync();
    public Task DisposeAsync() => _fixture.DisposeAsync();

    private static readonly object Lease = new { leaseSeconds = 60 };

    private async Task Create(string id, int priority = 0, string? parentId = null, string? approvalId = null)
    {
        var response = await _fixture.As("owner").PostAsJsonAsync("/tasks", new { id, priority, parentId, approvalId });
        Assert.Equal(HttpStatusCode.Created, response.StatusCode);
    }

    // The token of the latest claim of each task, as the agent that made it would keep it.
    private readonly Dictionary<string, Guid?> _tokens = new();

    private async Task<string?> Next(string agent)
    {
        var response = await _fixture.As(agent).PostAsJsonAsync("/tasks/next", Lease);
        if (response.StatusCode == HttpStatusCode.NoContent) return null;
        response.EnsureSuccessStatusCode();
        var next = (await response.Content.ReadFromJsonAsync<NextResponse>())!;
        _tokens[next.TaskId] = next.ClaimToken;
        return next.TaskId;
    }

    private sealed record NextResponse(string TaskId, Guid? ClaimToken);
    private sealed record ClaimResponse(Guid? ClaimToken);

    private Task<HttpResponseMessage> Heartbeat(string agent, string id, Guid? claimToken = null) =>
        _fixture.As(agent).PostAsJsonAsync($"/tasks/{id}/heartbeat",
            new { leaseSeconds = 60, claimToken = claimToken ?? _tokens.GetValueOrDefault(id) });

    private Task<HttpResponseMessage> Complete(string agent, string id, Guid? claimToken = null) =>
        _fixture.As(agent).PostAsJsonAsync($"/tasks/{id}/complete",
            new { claimToken = claimToken ?? _tokens.GetValueOrDefault(id) });

    private Task<HttpResponseMessage> Release(string agent, string id, string text, Guid? claimToken = null) =>
        _fixture.As(agent).PostAsJsonAsync($"/tasks/{id}/release",
            new { text, claimToken = claimToken ?? _tokens.GetValueOrDefault(id) });

    [Fact]
    public async Task Concurrent_claims_have_exactly_one_winner()
    {
        await Create("race");
        var results = await Task.WhenAll(Enumerable.Range(0, 20).Select(i =>
            _fixture.As(i % 2 == 0 ? "agent-a" : "agent-b").PostAsJsonAsync("/tasks/race/claim", Lease)));
        Assert.Equal(1, results.Count(r => r.StatusCode == HttpStatusCode.OK));
        Assert.Equal(19, results.Count(r => r.StatusCode == HttpStatusCode.Conflict));
    }

    [Fact]
    public async Task Next_follows_priority_and_waits_for_the_parent()
    {
        await Create("low", priority: 1);
        await Create("high", priority: 5);
        await Create("child", priority: 9, parentId: "high");

        Assert.Equal("high", await Next("agent-a"));
        Assert.Equal("low", await Next("agent-b"));
        Assert.Null(await Next("agent-b"));

        (await Complete("agent-a", "high")).EnsureSuccessStatusCode();
        Assert.Equal("child", await Next("agent-b"));
    }

    [Fact]
    public async Task Next_returns_another_task_while_one_is_being_claimed()
    {
        await Create("first", priority: 2);
        await Create("second", priority: 1);

        // Claim "first" inside a transaction that stays open, so its locks are still held.
        await using var connection = await _fixture.OpenDatabase();
        await using var transaction = (SqlTransaction)await connection.BeginTransactionAsync();
        await using var claim = new SqlCommand("coord.next_task", connection, transaction)
        { CommandType = CommandType.StoredProcedure };
        claim.Parameters.AddWithValue("@station", "holder");
        claim.Parameters.AddWithValue("@lease_seconds", 60);
        Assert.Equal("first", await claim.ExecuteScalarAsync());

        Assert.Equal("second", await Next("agent-a"));
        await transaction.RollbackAsync();
    }

    [Fact]
    public async Task Only_the_owner_can_approve_and_next_respects_it()
    {
        await Create("publish", approvalId: "ok-publish");
        Assert.Null(await Next("agent-a"));

        var refused = await _fixture.As("agent-a").PostAsync("/approvals/ok-publish", null);
        Assert.Equal(HttpStatusCode.Forbidden, refused.StatusCode);

        (await _fixture.As("owner").PostAsync("/approvals/ok-publish", null)).EnsureSuccessStatusCode();
        Assert.Equal("publish", await Next("agent-a"));
    }

    [Fact]
    public async Task Only_the_holder_can_extend_a_lease()
    {
        await Create("long");
        Assert.Equal("long", await Next("agent-a"));

        var other = await Heartbeat("agent-b", "long");
        Assert.Equal(HttpStatusCode.Conflict, other.StatusCode);
        var holder = await Heartbeat("agent-a", "long");
        Assert.Equal(HttpStatusCode.OK, holder.StatusCode);
    }

    [Fact]
    public async Task Unknown_key_is_rejected()
    {
        var response = await _fixture.As("stranger").PostAsJsonAsync("/tasks/next", Lease);
        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    private async Task<HttpResponseMessage> Claim(string agent, string id, int seconds = 60)
    {
        var response = await _fixture.As(agent).PostAsJsonAsync($"/tasks/{id}/claim", new { leaseSeconds = seconds });
        if (response.IsSuccessStatusCode)
            _tokens[id] = (await response.Content.ReadFromJsonAsync<ClaimResponse>())!.ClaimToken;
        return response;
    }

    private async Task<int> AuditCount(string taskId, string action)
    {
        await using var connection = await _fixture.OpenDatabase();
        await using var command = new SqlCommand(
            "SELECT COUNT(*) FROM coord.audit_log WHERE task_id = @t AND action = @a", connection);
        command.Parameters.AddWithValue("@t", taskId);
        command.Parameters.AddWithValue("@a", action);
        return (int)(await command.ExecuteScalarAsync())!;
    }

    [Fact]
    public async Task An_expired_lease_can_be_taken_over_and_is_audited()
    {
        await Create("stuck");
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-a", "stuck", seconds: 1)).StatusCode);
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-b", "stuck")).StatusCode);

        await Task.Delay(TimeSpan.FromSeconds(1.5));
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-b", "stuck")).StatusCode);
        Assert.Equal(1, await AuditCount("stuck", "lease_expired"));
    }

    // Two workers can share one API key, so the name alone does not say who holds a task.
    [Fact]
    public async Task A_worker_whose_claim_was_replaced_cannot_act_even_with_the_same_key()
    {
        await Create("shared");
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-a", "shared", seconds: 1)).StatusCode);
        var stale = _tokens["shared"];
        await Task.Delay(TimeSpan.FromSeconds(1.5));
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-a", "shared")).StatusCode);
        var current = _tokens["shared"];

        Assert.NotNull(current);
        Assert.NotEqual(stale, current);
        Assert.Equal(HttpStatusCode.Conflict, (await Heartbeat("agent-a", "shared", stale)).StatusCode);
        Assert.Equal(HttpStatusCode.Conflict, (await Release("agent-a", "shared", "giving up", stale)).StatusCode);
        Assert.Equal(HttpStatusCode.Conflict, (await Complete("agent-a", "shared", stale)).StatusCode);
        Assert.Equal(HttpStatusCode.OK, (await Complete("agent-a", "shared", current)).StatusCode);
    }

    [Fact]
    public async Task A_claim_token_is_required_to_act_on_a_task()
    {
        await Create("strict");
        Assert.Equal("strict", await Next("agent-a"));
        var agent = _fixture.As("agent-a");

        Assert.Equal(HttpStatusCode.BadRequest,
            (await agent.PostAsJsonAsync("/tasks/strict/heartbeat", Lease)).StatusCode);
        Assert.Equal(HttpStatusCode.BadRequest,
            (await agent.PostAsJsonAsync("/tasks/strict/release", new { text = "no token" })).StatusCode);
        Assert.Equal(HttpStatusCode.BadRequest,
            (await agent.PostAsJsonAsync("/tasks/strict/complete", new { })).StatusCode);
    }

    [Fact]
    public async Task Stopping_a_task_stops_its_children_and_resume_restores_them()
    {
        await Create("parent");
        await Create("child", parentId: "parent");
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-a", "parent")).StatusCode);

        var stop = await _fixture.As("owner").PostAsJsonAsync("/tasks/parent/stop", new { text = "wrong plan" });
        stop.EnsureSuccessStatusCode();
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-b", "child")).StatusCode);
        Assert.Null(await Next("agent-b"));

        var resume = await _fixture.As("owner").PostAsJsonAsync("/tasks/parent/resume", new { text = "plan fixed" });
        resume.EnsureSuccessStatusCode();
        // The claimed parent went back to available, so another agent can take it.
        Assert.Equal("parent", await Next("agent-b"));
        Assert.Equal(1, await AuditCount("child", "stop"));
        Assert.Equal(1, await AuditCount("child", "resume"));
    }

    [Fact]
    public async Task Only_the_owner_can_stop_or_resume()
    {
        await Create("guarded");
        var agent = _fixture.As("agent-a");
        Assert.Equal(HttpStatusCode.Forbidden,
            (await agent.PostAsJsonAsync("/tasks/guarded/stop", new { text = "no" })).StatusCode);
        Assert.Equal(HttpStatusCode.Forbidden,
            (await agent.PostAsJsonAsync("/tasks/guarded/resume", new { text = "no" })).StatusCode);
        Assert.Equal(HttpStatusCode.Forbidden,
            (await agent.PostAsJsonAsync("/tasks", new { id = "sneaky" })).StatusCode);
    }

    [Fact]
    public async Task Only_the_holder_can_release_and_a_reason_is_required()
    {
        await Create("work");
        Assert.Equal("work", await Next("agent-a"));

        var other = await Release("agent-b", "work", "mine now");
        Assert.Equal(HttpStatusCode.Conflict, other.StatusCode);
        var empty = await Release("agent-a", "work", " ");
        Assert.Equal(HttpStatusCode.BadRequest, empty.StatusCode);

        var holder = await Release("agent-a", "work", "blocked");
        Assert.Equal(HttpStatusCode.OK, holder.StatusCode);
        Assert.Equal("work", await Next("agent-b"));
    }

    [Fact]
    public async Task Only_the_holder_can_complete_and_a_completed_task_is_not_offered_again()
    {
        await Create("once");
        Assert.Equal("once", await Next("agent-a"));

        Assert.Equal(HttpStatusCode.Conflict, (await Complete("agent-b", "once")).StatusCode);
        Assert.Equal(HttpStatusCode.OK, (await Complete("agent-a", "once")).StatusCode);
        Assert.Equal(HttpStatusCode.Conflict, (await Complete("agent-a", "once")).StatusCode);
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-b", "once")).StatusCode);
        Assert.Null(await Next("agent-b"));
    }

    [Fact]
    public async Task A_handoff_can_be_read_by_id_and_both_steps_are_audited()
    {
        await Create("pass-on");
        var create = await _fixture.As("agent-a").PostAsJsonAsync("/tasks/pass-on/handoffs",
            new { to = "agent-b", payload = "result: 42" });
        create.EnsureSuccessStatusCode();
        var id = (await create.Content.ReadFromJsonAsync<HandoffCreated>())!.HandoffId;

        var read = await _fixture.As("agent-b").GetAsync($"/handoffs/{id}");
        Assert.Equal(HttpStatusCode.OK, read.StatusCode);
        Assert.Contains("result: 42", await read.Content.ReadAsStringAsync());
        Assert.Equal(HttpStatusCode.NotFound, (await _fixture.As("agent-b").GetAsync("/handoffs/999999")).StatusCode);
        Assert.Equal(1, await AuditCount("pass-on", "handoff_create"));
        Assert.Equal(1, await AuditCount("pass-on", "handoff_read"));
    }

    private sealed record HandoffCreated(long HandoffId);

    [Fact]
    public async Task Only_the_recipient_can_read_a_handoff()
    {
        await Create("private-note");
        var create = await _fixture.As("agent-a").PostAsJsonAsync("/tasks/private-note/handoffs",
            new { to = "agent-b", payload = "for agent-b only" });
        var id = (await create.Content.ReadFromJsonAsync<HandoffCreated>())!.HandoffId;

        // Everyone else gets the same answer as for an ID that does not exist.
        foreach (var other in new[] { "agent-a", "owner" })
            Assert.Equal(HttpStatusCode.NotFound, (await _fixture.As(other).GetAsync($"/handoffs/{id}")).StatusCode);

        // The refusals did not mark the handoff as read, and they are audited.
        Assert.Equal(0, await AuditCount("private-note", "handoff_read"));
        Assert.Equal(2, await AuditCount("private-note", "handoff_read_denied"));

        var recipient = await _fixture.As("agent-b").GetAsync($"/handoffs/{id}");
        Assert.Equal(HttpStatusCode.OK, recipient.StatusCode);
        Assert.Contains("for agent-b only", await recipient.Content.ReadAsStringAsync());
        Assert.Equal(1, await AuditCount("private-note", "handoff_read"));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-5)]
    [InlineData(86_401)]
    public async Task A_lease_outside_the_allowed_range_is_rejected(int seconds)
    {
        var response = await _fixture.As("agent-a").PostAsJsonAsync("/tasks/next", new { leaseSeconds = seconds });
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    private async Task CreateWithLimit(string id, int? maxAttempts)
    {
        var response = await _fixture.As("owner").PostAsJsonAsync("/tasks", new { id, maxAttempts });
        Assert.Equal(HttpStatusCode.Created, response.StatusCode);
    }

    private async Task GiveUp(string agent, string id) =>
        (await Release(agent, id, "could not finish")).EnsureSuccessStatusCode();

    private async Task<string?> EffectiveState(string id)
    {
        await using var connection = await _fixture.OpenDatabase();
        await using var command = new SqlCommand("SELECT effective_state FROM coord.task_state WHERE task_id = @t", connection);
        command.Parameters.AddWithValue("@t", id);
        return (string?)await command.ExecuteScalarAsync();
    }

    [Fact]
    public async Task A_task_is_not_offered_again_after_its_attempts_are_used_up()
    {
        await CreateWithLimit("flaky", maxAttempts: 2);
        Assert.Equal("flaky", await Next("agent-a"));
        await GiveUp("agent-a", "flaky");
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-b", "flaky")).StatusCode);
        await GiveUp("agent-b", "flaky");

        Assert.Equal("failed", await EffectiveState("flaky"));
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-a", "flaky")).StatusCode);
        Assert.Null(await Next("agent-a"));
    }

    [Fact]
    public async Task A_task_whose_lease_keeps_expiring_ends_up_failed()
    {
        await CreateWithLimit("hung", maxAttempts: 2);
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-a", "hung", seconds: 1)).StatusCode);
        await Task.Delay(TimeSpan.FromSeconds(1.5));
        Assert.Equal(HttpStatusCode.OK, (await Claim("agent-b", "hung", seconds: 1)).StatusCode);
        await Task.Delay(TimeSpan.FromSeconds(1.5));

        Assert.Equal("failed", await EffectiveState("hung"));
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-a", "hung")).StatusCode);
        Assert.Null(await Next("agent-a"));
    }

    [Fact]
    public async Task The_default_limit_is_three_attempts()
    {
        await Create("default-limit");
        for (var attempt = 1; attempt <= 3; attempt++)
        {
            Assert.Equal("default-limit", await Next("agent-a"));
            await GiveUp("agent-a", "default-limit");
        }
        Assert.Null(await Next("agent-a"));
        Assert.Equal("failed", await EffectiveState("default-limit"));
    }

    [Fact]
    public async Task The_owner_can_give_a_failed_task_a_fresh_set_of_attempts()
    {
        await CreateWithLimit("retry-me", maxAttempts: 1);
        Assert.Equal("retry-me", await Next("agent-a"));
        await GiveUp("agent-a", "retry-me");
        Assert.Null(await Next("agent-a"));

        Assert.Equal(HttpStatusCode.Forbidden,
            (await _fixture.As("agent-a").PostAsJsonAsync("/tasks/retry-me/retry", new { text = "please" })).StatusCode);
        (await _fixture.As("owner").PostAsJsonAsync("/tasks/retry-me/retry", new { text = "bug fixed" })).EnsureSuccessStatusCode();
        Assert.Equal(1, await AuditCount("retry-me", "retry"));
        Assert.Equal("retry-me", await Next("agent-b"));

        // A task that is not failed cannot be reset: that would hide a running attempt.
        Assert.Equal(HttpStatusCode.Conflict,
            (await _fixture.As("owner").PostAsJsonAsync("/tasks/retry-me/retry", new { text = "again" })).StatusCode);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(11)]
    public async Task The_attempt_limit_must_be_between_1_and_10(int limit)
    {
        var response = await _fixture.As("owner").PostAsJsonAsync("/tasks", new { id = "bad-limit", maxAttempts = limit });
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    [Fact]
    public async Task Claiming_an_unknown_task_is_refused()
    {
        Assert.Equal(HttpStatusCode.Conflict, (await Claim("agent-a", "nothing-here")).StatusCode);
    }
}
