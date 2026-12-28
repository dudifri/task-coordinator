using System.Net.Http.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace TaskCoordinator.Tests;

/// <summary>Builds a fresh database from the scripts in sql/ and hosts the API against it.</summary>
public sealed class CoordinatorFixture : IAsyncLifetime
{
    private readonly string _server = Environment.GetEnvironmentVariable("COORDINATOR_TEST_SQL")
        ?? throw new InvalidOperationException("Set COORDINATOR_TEST_SQL to a SQL Server connection string.");
    private readonly string _database = "coord_test_" + Guid.NewGuid().ToString("N")[..8];
    private readonly IReadOnlyDictionary<string, string?> _extraSettings;
    private WebApplicationFactory<Program> _factory = null!;

    /// <param name="extraSettings">Extra configuration for the API under test, such as the notification webhook.</param>
    public CoordinatorFixture(IReadOnlyDictionary<string, string?>? extraSettings = null,
        Microsoft.Extensions.Logging.ILoggerProvider? logProvider = null)
    {
        _extraSettings = extraSettings ?? new Dictionary<string, string?>();
        _logProvider = logProvider;
    }

    private readonly Microsoft.Extensions.Logging.ILoggerProvider? _logProvider;

    public async Task InitializeAsync()
    {
        await using var connection = new SqlConnection(_server);
        await connection.OpenAsync();
        foreach (var script in Directory.GetFiles(Path.Combine(RepositoryRoot(), "sql"), "*.sql").Order())
        {
            var text = (await File.ReadAllTextAsync(script)).Replace("$(DbName)", _database);
            foreach (var batch in Regex.Split(text, @"^\s*GO\s*$", RegexOptions.Multiline))
            {
                if (string.IsNullOrWhiteSpace(batch)) continue;
                await using var command = new SqlCommand(batch, connection);
                await command.ExecuteNonQueryAsync();
            }
        }

        var settings = new Dictionary<string, string?>
        {
            ["ConnectionStrings:Coordinator"] =
                new SqlConnectionStringBuilder(_server) { InitialCatalog = _database }.ConnectionString
        };
        var clients = new[] { ("owner", "owner"), ("agent-a", "agent"), ("agent-b", "agent") };
        for (var i = 0; i < clients.Length; i++)
        {
            settings[$"Clients:{i}:Name"] = clients[i].Item1;
            settings[$"Clients:{i}:Role"] = clients[i].Item2;
            settings[$"Clients:{i}:Key"] = "test-" + clients[i].Item1;
        }
        foreach (var (key, value) in _extraSettings) settings[key] = value;
        _factory = new WebApplicationFactory<Program>().WithWebHostBuilder(b =>
        {
            foreach (var (key, value) in settings) b.UseSetting(key, value);
            if (_logProvider is not null) b.ConfigureLogging(l => l.AddProvider(_logProvider));
        });
    }

    /// <param name="station">The X-Station header. Agents must send one, so they get a default;
    /// pass an empty string to send none.</param>
    public HttpClient As(string name, string? station = null)
    {
        var client = _factory.CreateClient();
        client.DefaultRequestHeaders.Add("X-Api-Key", "test-" + name);
        station ??= name == "owner" ? "" : "test-station";
        if (station.Length > 0) client.DefaultRequestHeaders.Add("X-Station", station);
        return client;
    }

    /// <summary>A direct connection to the test database, for tests that must hold a transaction open.</summary>
    public async Task<SqlConnection> OpenDatabase()
    {
        var connection = new SqlConnection(
            new SqlConnectionStringBuilder(_server) { InitialCatalog = _database }.ConnectionString);
        await connection.OpenAsync();
        return connection;
    }

    public async Task DisposeAsync()
    {
        await _factory.DisposeAsync();
        SqlConnection.ClearAllPools();
        await using var connection = new SqlConnection(_server);
        await connection.OpenAsync();
        await using var command = new SqlCommand($"DROP DATABASE [{_database}]", connection);
        await command.ExecuteNonQueryAsync();
    }

    private static string RepositoryRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !Directory.Exists(Path.Combine(directory.FullName, "sql")))
            directory = directory.Parent;
        return directory?.FullName ?? throw new InvalidOperationException("sql/ folder not found.");
    }
}
