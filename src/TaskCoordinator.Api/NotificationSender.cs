using System.Net.Http.Json;

namespace TaskCoordinator.Api;

/// <summary>
/// Sends the owner's notifications to a webhook. It only runs when Notifications:WebhookUrl is set.
/// The URL is a secret (for example a chat webhook): it comes from configuration, and is never logged.
/// Delivery is at least once: if the receiver answers but the answer is lost, the message arrives twice.
/// </summary>
public sealed class NotificationSender(
    IConfiguration config, Database db, IHttpClientFactory http, ILogger<NotificationSender> log) : BackgroundService
{
    public const string ClientName = "notifications";
    private const int HoldSeconds = 60;
    private const int MaxRetryDelaySeconds = 3600;

    private readonly string? _url = config["Notifications:WebhookUrl"];
    private readonly int _pollSeconds = Math.Max(1, config.GetValue("Notifications:PollSeconds", 5));
    private readonly int _retryBaseSeconds = Math.Max(1, config.GetValue("Notifications:RetryBaseSeconds", 10));
    private readonly int _maxAttempts = Math.Clamp(config.GetValue("Notifications:MaxAttempts", 8), 1, 100);

    protected override async Task ExecuteAsync(CancellationToken stop)
    {
        if (string.IsNullOrWhiteSpace(_url))
        {
            log.LogInformation("No notification webhook is configured; notifications wait in the database.");
            return;
        }

        while (!stop.IsCancellationRequested)
        {
            try
            {
                var rows = await db.Call("coord.take_notification", stop,
                    ("@max_attempts", _maxAttempts), ("@hold_seconds", HoldSeconds));
                if (rows.Count == 0) { await Task.Delay(TimeSpan.FromSeconds(_pollSeconds), stop); continue; }
                await Deliver(rows[0], stop);
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            catch (Exception e)
            {
                // A database hiccup must not end the sender. Nothing secret is in this message.
                log.LogWarning("Notification sender error: {Type}", e.GetType().Name);
                try { await Task.Delay(TimeSpan.FromSeconds(_pollSeconds), stop); } catch (OperationCanceledException) { }
            }
        }
    }

    private async Task Deliver(Dictionary<string, object?> row, CancellationToken stop)
    {
        var id = (long)row["notification_id"]!;
        var attempts = (int)row["attempts"]!;
        var taskId = (string)row["task_id"]!;
        var approvalId = row["approval_id"] as string;
        var message = new
        {
            @event = (string)row["event"]!,
            taskId,
            approvalId,
            createdAt = ((DateTime)row["created_at"]!).ToString("s"),
            text = $"Task '{taskId}' is waiting for your approval '{approvalId}'.",
        };

        string? error = null;
        try
        {
            var response = await http.CreateClient(ClientName).PostAsJsonAsync(_url, message, stop);
            if (!response.IsSuccessStatusCode) error = $"HTTP {(int)response.StatusCode}";
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException)
        {
            if (stop.IsCancellationRequested) throw;
            error = e.GetType().Name;
        }

        if (error is null) { await db.Call("coord.mark_notification_sent", stop, ("@notification_id", id)); return; }

        // Wait 1x, 2x, 4x ... the base delay between attempts, at most an hour.
        var delay = (int)Math.Min(MaxRetryDelaySeconds, _retryBaseSeconds * Math.Pow(2, attempts - 1));
        await db.Call("coord.mark_notification_failed", stop, ("@notification_id", id), ("@error", error),
            ("@retry_in_seconds", delay), ("@max_attempts", _maxAttempts));
    }
}
