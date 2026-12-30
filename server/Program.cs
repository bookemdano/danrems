// DanRems server: the thin layer between the apps and the home Postgres (schema danrems in cc_log).
// It keeps no logic of its own. Devices hold a full local copy, change it offline, and sync:
//   GET  /api/sync?since=<the "now" from the last sync>  -> everything changed since then
//   POST /api/push  { items: [...], completions: [...] }  -> upsert whole rows, last write wins
// Rows travel as Postgres builds and reads them (to_jsonb / jsonb_populate_recordset), so a new column
// needs only the schema and the two column lists below. Reachable over Tailscale only (HomeProxy /danrems).
using System.Reflection;
using System.Text.Json;
using System.Text.RegularExpressions;
using Npgsql;

var version = Assembly.GetExecutingAssembly().GetName().Version!.ToString(3);
var schema = Environment.GetEnvironmentVariable("DANREMS_SCHEMA") ?? "danrems";
if (!Regex.IsMatch(schema, "^[a-z_]+$")) throw new Exception("Bad DANREMS_SCHEMA");
var port = Environment.GetEnvironmentVariable("DANREMS_PORT") ?? "5076";

// The secret is a postgresql:// URL like the other apps' (never logged).
var uri = new Uri(Environment.GetEnvironmentVariable("PgDanRemsUrl") ?? throw new Exception("PgDanRemsUrl is not set"));
var user = uri.UserInfo.Split(':', 2);
var db = NpgsqlDataSource.Create(new NpgsqlConnectionStringBuilder
{
    Host = uri.Host, Port = uri.Port > 0 ? uri.Port : 5432, Database = uri.AbsolutePath.Trim('/'),
    Username = Uri.UnescapeDataString(user[0]), Password = Uri.UnescapeDataString(user[1]),
    SslMode = SslMode.Require,
}.ConnectionString);

// (column, value when the device leaves it out)
(string col, string? fallback)[] itemCols =
[
    ("title", null), ("kind", "'other'"), ("place", null), ("notes", null), ("points", null), ("priority", null),
    ("fun", "false"), ("wip", "false"), ("outdoor", "false"), ("repeat_every", null), ("repeat_unit", null),
    ("repeat_from", "'done'"), ("grace_days", null), ("lands_on", null), ("season_from", null), ("season_to", null),
    ("rotation", "'{}'"), ("questions", "'{}'"), ("due", null), ("due_time", null), ("last_done", null),
    ("done_at", null), ("stopped_at", null), ("deleted_at", null), ("apple_id", null), ("apple_list", null),
];
(string col, string? fallback)[] completionCols =
[
    ("item_id", null), ("done_at", null), ("turn", null), ("answers", null), ("apple_id", null), ("deleted_at", null),
];

string Upsert(string table, (string col, string? fallback)[] cols) => $"""
    INSERT INTO {schema}.{table} (id, {string.Join(", ", cols.Select(c => c.col))})
    SELECT coalesce(r.id, gen_random_uuid()), {string.Join(", ", cols.Select(c => c.fallback is null ? $"r.{c.col}" : $"coalesce(r.{c.col}, {c.fallback})"))}
    FROM jsonb_populate_recordset(null::{schema}.{table}, $1::jsonb) r
    ON CONFLICT (id) DO UPDATE SET {string.Join(", ", cols.Select(c => $"{c.col} = EXCLUDED.{c.col}"))}
    """;

var app = WebApplication.CreateBuilder(args).Build();
app.Urls.Add($"http://0.0.0.0:{port}");

app.MapGet("/api/version", () => Results.Json(new { version, schema }));

// "since" is handed back exactly as the last sync's "now", so it goes to Postgres as text: parsing it
// here would drop the microseconds and resend (or miss) rows changed in the same millisecond.
app.MapGet("/api/sync", async (string? since) =>
{
    await using var cmd = db.CreateCommand($"""
        SELECT json_build_object(
            'now', now(),
            'items', (SELECT coalesce(json_agg(to_jsonb(i)), '[]') FROM {schema}.items i
                      WHERE $1::text IS NULL OR i.updated_at > $1::text::timestamptz),
            'completions', (SELECT coalesce(json_agg(to_jsonb(c)), '[]') FROM {schema}.completions c
                      WHERE $1::text IS NULL OR c.updated_at > $1::text::timestamptz))::text
        """);
    cmd.Parameters.Add(new NpgsqlParameter { Value = (object?)since ?? DBNull.Value, NpgsqlDbType = NpgsqlTypes.NpgsqlDbType.Text });
    return Results.Text((string)(await cmd.ExecuteScalarAsync())!, "application/json");
});

app.MapPost("/api/push", async (JsonElement body) =>
{
    string Part(string name) => body.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.Array ? p.GetRawText() : "[]";
    await using var conn = await db.OpenConnectionAsync();
    await using var tx = await conn.BeginTransactionAsync();
    // Items first: a completion points at its item.
    var counts = new int[2];
    var parts = new[] { ("items", itemCols, Part("items")), ("completions", completionCols, Part("completions")) };
    for (var i = 0; i < parts.Length; i++)
    {
        await using var cmd = new NpgsqlCommand(Upsert(parts[i].Item1, parts[i].Item2), conn, tx);
        cmd.Parameters.Add(new NpgsqlParameter { Value = parts[i].Item3, NpgsqlDbType = NpgsqlTypes.NpgsqlDbType.Text });
        counts[i] = await cmd.ExecuteNonQueryAsync();
    }
    await tx.CommitAsync();
    return Results.Json(new { items = counts[0], completions = counts[1] });
});

app.Run();
