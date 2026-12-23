using System.Data;
using Microsoft.Data.SqlClient;

namespace TaskCoordinator.Api;

/// <summary>Calls the stored procedures. The atomic rules stay in the database.</summary>
public sealed class Database(IConfiguration config)
{
    public async Task<List<Dictionary<string, object?>>> Call(
        string procedure, CancellationToken ct, params (string Name, object? Value)[] args)
    {
        await using var connection = new SqlConnection(config.GetConnectionString("Coordinator"));
        await connection.OpenAsync(ct);
        await using var command = new SqlCommand(procedure, connection) { CommandType = CommandType.StoredProcedure };
        foreach (var (name, value) in args)
            command.Parameters.AddWithValue(name, value ?? DBNull.Value);

        var rows = new List<Dictionary<string, object?>>();
        await using var reader = await command.ExecuteReaderAsync(ct);
        while (await reader.ReadAsync(ct))
        {
            var row = new Dictionary<string, object?>();
            for (var i = 0; i < reader.FieldCount; i++)
                row[reader.GetName(i)] = reader.IsDBNull(i) ? null : reader.GetValue(i);
            rows.Add(row);
        }
        return rows;
    }
}
