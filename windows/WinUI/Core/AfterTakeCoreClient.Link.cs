// AfterTakeCoreClient.Link.cs: AfterTake Link, the server the iPhone app talks to.
//
// A part of AfterTakeCoreClient (AfterTakeCoreClient.cs has the handle, Command and the shared helpers).
// No WinUI type is used here: the file compiles in the plain test project too (Core.Tests).

using System.Text.Json.Nodes;

namespace AfterTake.Core;

public sealed partial class AfterTakeCoreClient
{
    // MARK: AfterTake Link (the iPhone app, over Tailscale)

    /// <summary>Starts the Link server; answers its status (as <see cref="GetLinkStatus"/>). Already running,
    /// answers the status of the one running. Defaults to Tailscale or loopback on port 48120.
    /// Set <paramref name="allowLan"/> to true to permit plaintext private LAN clients. Defaults include
    /// the paired phones in %APPDATA%\AfterTake\link.json, the pairing window open for 300 s. Tests pass
    /// <c>bindHost: "127.0.0.1", port: 0</c> and their own <paramref name="tokenStorePath"/>.</summary>
    public JsonObject StartLink(string? bindHost = null, int? port = null, string? tokenStorePath = null, double? pairingSeconds = null, string? serverName = null, string? cacheDir = null, string? transcoder = null, bool? allowLan = null) =>
        Command(new { type = "StartLink", bind_host = bindHost, allow_lan = allowLan, port, token_store_path = tokenStorePath, pairing_seconds = pairingSeconds, server_name = serverName, cache_dir = cacheDir, transcoder });

    /// <summary>Stops it: every connection closes. Returns whether one was running.</summary>
    public bool StopLink() => Command(new { type = "StopLink" })["stopped"]?.GetValue<bool>() == true;

    /// <summary><c>running</c>, <c>port</c>, <c>pin</c>, <c>pairing_open</c> (and <c>pairing_seconds_left</c>),
    /// <c>connected</c> (phones with the event stream open), <c>devices</c>, <c>tailscale_addresses</c> and
    /// <c>local_addresses</c> (<c>{name, ip}</c>), <c>tailscale_connected</c>, <c>pairing_uri</c>
    /// (<c>aftertake-link://pair?…</c>, for the QR code) and <c>pairing_host_is_tailscale</c>.</summary>
    public JsonObject GetLinkStatus() => Command(new { type = "GetLinkStatus" });

    /// <summary>A new PIN, and the pairing window open again; returns the status with the new <c>pin</c>.</summary>
    public JsonObject RotateLinkPin(double? pairingSeconds = null) => Command(new { type = "RotateLinkPin", pairing_seconds = pairingSeconds });

    public JsonObject OpenLinkPairing(double? seconds = null) => Command(new { type = "OpenLinkPairing", seconds });

    public JsonObject CloseLinkPairing() => Command(new { type = "CloseLinkPairing" });

    /// <summary>One phone's pairing ends (<paramref name="deviceId"/>), or every phone's (null); every open
    /// session ends with it.</summary>
    public JsonObject RevokeLinkDevices(string? deviceId = null) => Command(new { type = "RevokeLinkDevices", device_id = deviceId });
}
