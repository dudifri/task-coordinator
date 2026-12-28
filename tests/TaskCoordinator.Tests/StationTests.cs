using System.Net;
using System.Net.Http.Json;
using Microsoft.Data.SqlClient;

namespace TaskCoordinator.Tests;

/// <summary>An agent says which station it runs on, and the audit log keeps it. The owner may.</summary>
public sealed class StationTests : IAsyncLifetime
{
    private readonly CoordinatorFixture _fixture = new();

    public Task InitializeAsync() => _fixture.InitializeAsync();
    public Task DisposeAsync() => _fixture.DisposeAsync();

    private HttpClient As(string name, string? station) => _fixture.As(name, station ?? "");

    // The station of each audit row of a task, oldest first.
    private async Task<List<string?>> Stations(string taskId)
    {
        await using var connection = await _fixture.OpenDatabase();
        await using var command = new SqlCommand(
            "SELECT reported_station FROM coord.audit_log WHERE task_id = @t ORDER BY id", connection);
        command.Parameters.AddWithValue("@t", taskId);
        var stations = new List<string?>();
        await using var reader = await command.ExecuteReaderAsync();
        while (await reader.ReadAsync()) stations.Add(reader.IsDBNull(0) ? null : reader.GetString(0));
        return stations;
    }

    [Fact]
    public async Task The_audit_log_keeps_the_station_that_sent_each_request()
    {
        var created = await As("owner", null).PostAsJsonAsync("/tasks", new { id = "where" });
        Assert.Equal(HttpStatusCode.Created, created.StatusCode);
        (await As("agent-a", "desktop").PostAsJsonAsync("/tasks/where/claim", new { leaseSeconds = 60 }))
            .EnsureSuccessStatusCode();
        var before = (await Stations("where")).Count;
        (await As("agent-b", "laptop").PostAsJsonAsync("/tasks/where/claim", new { leaseSeconds = 60 }))
            .Dispose();

        var stations = await Stations("where");
        Assert.Equal("desktop", stations[before - 1]);
        Assert.Equal("laptop", stations[^1]);
    }

    // Connections are pooled: the station of one request must not stay for the next.
    [Fact]
    public async Task A_request_without_a_station_records_none()
    {
        await As("owner", "desktop").PostAsJsonAsync("/tasks", new { id = "named" });
        await As("owner", null).PostAsJsonAsync("/tasks", new { id = "unnamed" });

        Assert.All(await Stations("named"), s => Assert.Equal("desktop", s));
        Assert.NotEmpty(await Stations("unnamed"));
        Assert.All(await Stations("unnamed"), Assert.Null);
    }

    // A takeover writes "lease_expired" under the previous holder: the new caller's station is not theirs.
    [Fact]
    public async Task An_expired_lease_is_not_recorded_with_the_station_that_took_over()
    {
        await As("owner", null).PostAsJsonAsync("/tasks", new { id = "taken" });
        (await As("agent-a", "desktop").PostAsJsonAsync("/tasks/taken/claim", new { leaseSeconds = 1 }))
            .EnsureSuccessStatusCode();
        await Task.Delay(TimeSpan.FromSeconds(1.5));
        (await As("agent-b", "laptop").PostAsJsonAsync("/tasks/taken/claim", new { leaseSeconds = 60 }))
            .EnsureSuccessStatusCode();

        await using var connection = await _fixture.OpenDatabase();
        await using var command = new SqlCommand(
            "SELECT COUNT(*) FROM coord.audit_log WHERE task_id = 'taken' AND action = 'lease_expired' AND reported_station IS NULL",
            connection);
        Assert.Equal(1, (int)(await command.ExecuteScalarAsync())!);
        Assert.Equal("laptop", (await Stations("taken"))[^1]);
    }

    [Fact]
    public async Task An_agent_must_say_its_station_and_the_owner_may_leave_it_out()
    {
        var owner = await As("owner", null).PostAsJsonAsync("/tasks", new { id = "required" });
        Assert.Equal(HttpStatusCode.Created, owner.StatusCode);

        var agent = await As("agent-a", null).PostAsJsonAsync("/tasks/next", new { leaseSeconds = 60 });
        Assert.Equal(HttpStatusCode.BadRequest, agent.StatusCode);
        Assert.Contains("station_required", await agent.Content.ReadAsStringAsync());
    }

    [Theory]
    [InlineData("two words")]
    [InlineData("semi;colon")]
    [InlineData("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")]
    public async Task A_station_name_that_is_not_plain_is_rejected(string station)
    {
        var response = await As("agent-a", station).PostAsJsonAsync("/tasks/next", new { leaseSeconds = 60 });
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }
}
