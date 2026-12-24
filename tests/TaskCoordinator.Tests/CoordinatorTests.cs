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

    private async Task<string?> Next(string agent)
    {
        var response = await _fixture.As(agent).PostAsJsonAsync("/tasks/next", Lease);
        if (response.StatusCode == HttpStatusCode.NoContent) return null;
        response.EnsureSuccessStatusCode();
        return (await response.Content.ReadFromJsonAsync<NextResponse>())!.TaskId;
    }

    private sealed record NextResponse(string TaskId);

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

        (await _fixture.As("agent-a").PostAsync("/tasks/high/complete", null)).EnsureSuccessStatusCode();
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

        var other = await _fixture.As("agent-b").PostAsJsonAsync("/tasks/long/heartbeat", Lease);
        Assert.Equal(HttpStatusCode.Conflict, other.StatusCode);
        var holder = await _fixture.As("agent-a").PostAsJsonAsync("/tasks/long/heartbeat", Lease);
        Assert.Equal(HttpStatusCode.OK, holder.StatusCode);
    }

    [Fact]
    public async Task Unknown_key_is_rejected()
    {
        var response = await _fixture.As("stranger").PostAsJsonAsync("/tasks/next", Lease);
        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }
}
