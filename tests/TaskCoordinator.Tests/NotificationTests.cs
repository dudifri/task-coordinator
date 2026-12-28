using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace TaskCoordinator.Tests;

/// <summary>A small web server standing in for the owner's webhook. It records what it receives.</summary>
public sealed class FakeWebhook : IAsyncDisposable
{
    private readonly WebApplication _app;
    private int _failuresLeft;
    // Shaped like a chat service address: the secret is part of the path.
    public const string SecretPath = "/bot123456:SECRET-TOKEN-VALUE/sendMessage";
    public ConcurrentQueue<JsonElement> Received { get; } = new();
    public int Calls;
    public string Url { get; }

    public FakeWebhook(int failFirst = 0, bool alwaysFail = false)
    {
        _failuresLeft = alwaysFail ? int.MaxValue : failFirst;
        var builder = WebApplication.CreateBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        _app = builder.Build();
        _app.MapPost(SecretPath, async (HttpContext http) =>
        {
            Interlocked.Increment(ref Calls);
            if (Interlocked.Decrement(ref _failuresLeft) >= 0) return Results.StatusCode(500);
            Received.Enqueue(await http.Request.ReadFromJsonAsync<JsonElement>());
            return Results.Ok();
        });
        _app.Start();
        Url = _app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!
            .Addresses.First() + SecretPath;
    }

    public ValueTask DisposeAsync() => _app.DisposeAsync();
}

public sealed class NotificationTests : IAsyncLifetime
{
    private FakeWebhook _webhook = null!;
    private CoordinatorFixture _fixture = null!;

    // A fake that fails or not is chosen per test, so the fixture is built inside each test.
    public Task InitializeAsync() => Task.CompletedTask;
    public async Task DisposeAsync()
    {
        if (_fixture is not null) await _fixture.DisposeAsync();
        if (_webhook is not null) await _webhook.DisposeAsync();
    }

    private sealed class CapturingLogger : ILoggerProvider, ILogger
    {
        public ConcurrentQueue<string> Lines { get; } = new();
        public ILogger CreateLogger(string categoryName) => this;
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter) =>
            Lines.Enqueue(formatter(state, exception) + " " + exception);
        public void Dispose() { }
    }

    private readonly CapturingLogger _logs = new();

    private async Task Start(FakeWebhook? webhook, int maxAttempts = 5)
    {
        _webhook = webhook!;
        var settings = new Dictionary<string, string?>
        {
            ["Notifications:PollSeconds"] = "1",
            ["Notifications:RetryBaseSeconds"] = "1",
            ["Notifications:MaxAttempts"] = maxAttempts.ToString(),
        };
        if (webhook is not null) settings["Notifications:WebhookUrl"] = webhook.Url;
        _fixture = new CoordinatorFixture(settings, _logs);
        await _fixture.InitializeAsync();
    }

    private async Task Create(string id, string? approvalId = null)
    {
        var response = await _fixture.As("owner").PostAsJsonAsync("/tasks", new { id, approvalId });
        Assert.Equal(HttpStatusCode.Created, response.StatusCode);
    }

    private async Task<(int Attempts, bool Sent, bool GaveUp)?> Row(string taskId)
    {
        await using var connection = await _fixture.OpenDatabase();
        await using var command = new SqlCommand(
            "SELECT attempts, sent_at, gave_up_at FROM coord.notifications WHERE task_id = @t", connection);
        command.Parameters.AddWithValue("@t", taskId);
        await using var reader = await command.ExecuteReaderAsync();
        if (!await reader.ReadAsync()) return null;
        return (reader.GetInt32(0), !reader.IsDBNull(1), !reader.IsDBNull(2));
    }

    private static async Task Eventually(Func<Task<bool>> condition, int seconds = 15)
    {
        var until = DateTime.UtcNow.AddSeconds(seconds);
        while (DateTime.UtcNow < until)
        {
            if (await condition()) return;
            await Task.Delay(200);
        }
        Assert.Fail("Condition not met in time.");
    }

    [Fact]
    public async Task The_owner_is_told_when_a_task_waits_for_approval()
    {
        await using var webhook = new FakeWebhook();
        await Start(webhook);
        await Create("publish", approvalId: "ok-publish");

        await Eventually(async () => (await Row("publish"))?.Sent == true);
        var message = Assert.Single(webhook.Received);
        Assert.Equal("approval_needed", message.GetProperty("event").GetString());
        Assert.Equal("publish", message.GetProperty("taskId").GetString());
        Assert.Equal("ok-publish", message.GetProperty("approvalId").GetString());
        Assert.Contains("publish", message.GetProperty("text").GetString());
    }

    [Fact]
    public async Task A_task_that_needs_no_approval_or_is_already_approved_sends_nothing()
    {
        await using var webhook = new FakeWebhook();
        await Start(webhook);
        await Create("plain");
        (await _fixture.As("owner").PostAsync("/approvals/ok-early", null)).EnsureSuccessStatusCode();
        await Create("pre-approved", approvalId: "ok-early");

        await Task.Delay(TimeSpan.FromSeconds(3));
        Assert.Null(await Row("plain"));
        Assert.Null(await Row("pre-approved"));
        Assert.Empty(webhook.Received);
    }

    [Fact]
    public async Task A_failed_delivery_is_retried_until_it_arrives()
    {
        await using var webhook = new FakeWebhook(failFirst: 2);
        await Start(webhook);
        await Create("flaky-delivery", approvalId: "ok-1");

        await Eventually(async () => (await Row("flaky-delivery"))?.Sent == true);
        Assert.Equal(3, (await Row("flaky-delivery"))!.Value.Attempts);
        Assert.Single(webhook.Received);
    }

    [Fact]
    public async Task Delivery_stops_after_the_attempt_limit_and_creating_the_task_still_worked()
    {
        await using var webhook = new FakeWebhook(alwaysFail: true);
        await Start(webhook, maxAttempts: 2);
        await Create("hopeless", approvalId: "ok-2");

        await Eventually(async () => (await Row("hopeless"))?.GaveUp == true);
        var row = (await Row("hopeless"))!.Value;
        Assert.Equal(2, row.Attempts);
        Assert.False(row.Sent);
        await Task.Delay(TimeSpan.FromSeconds(3));
        Assert.Equal(2, webhook.Calls);
    }

    [Fact]
    public async Task The_webhook_address_never_appears_in_logs()
    {
        await using var webhook = new FakeWebhook(failFirst: 1);
        await Start(webhook);
        await Create("quiet-logs", approvalId: "ok-4");
        await Eventually(async () => (await Row("quiet-logs"))?.Sent == true);

        Assert.NotEmpty(_logs.Lines);
        Assert.DoesNotContain(_logs.Lines, line => line.Contains("SECRET-TOKEN-VALUE"));
    }

    [Fact]
    public async Task Without_a_webhook_the_task_is_created_and_the_notification_waits()
    {
        await Start(webhook: null);
        await Create("quiet", approvalId: "ok-3");

        await Task.Delay(TimeSpan.FromSeconds(3));
        var row = (await Row("quiet"))!.Value;
        Assert.Equal(0, row.Attempts);
        Assert.False(row.Sent);
    }
}
