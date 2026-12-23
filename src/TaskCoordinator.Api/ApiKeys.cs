using System.Security.Cryptography;
using System.Text;

namespace TaskCoordinator.Api;

public sealed record Client(string Name, string Key, string Role);

/// <summary>Resolves the caller from the X-Api-Key header, so a caller cannot choose its own name.</summary>
public sealed class ApiKeys(IConfiguration config)
{
    public const string Header = "X-Api-Key";

    public Client? Find(string? key)
    {
        if (string.IsNullOrEmpty(key)) return null;
        var given = Encoding.UTF8.GetBytes(key);
        var clients = config.GetSection("Clients").Get<Client[]>() ?? [];
        return clients.FirstOrDefault(c =>
            !string.IsNullOrEmpty(c.Key) &&
            CryptographicOperations.FixedTimeEquals(given, Encoding.UTF8.GetBytes(c.Key)));
    }
}
