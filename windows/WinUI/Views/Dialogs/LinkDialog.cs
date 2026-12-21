// LinkDialog.cs: AfterTake Link (pairing the iPhone app).

using System;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using D2DColor = Windows.UI.Color;

namespace AfterTake;

/// <summary>Starts the Link server (or takes the one running) and shows how a phone pairs with it: the QR
/// code of the pairing link, the PIN, the address, the paired phones. The server keeps to Tailscale or the
/// loopback: this dialog never asks for the LAN.</summary>
internal sealed class LinkDialog
{
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private readonly FrameworkElement _root;

    public LinkDialog(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
        _root = host.Root;
    }

    public async Task ShowAsync()
    {
        // StartLink is idempotent and returns the current status.
        JsonObject state = await _host.BlockingCommandAsync(() => _core.StartLink());
        var content = new StackPanel { Spacing = 8, MinWidth = 420 };
        var qr = new CanvasControl { Width = 220, Height = 220, HorizontalAlignment = HorizontalAlignment.Center };
        bool[,]? matrix = null;
        var info = new TextBlock { HorizontalAlignment = HorizontalAlignment.Center, FontSize = 16 };
        var uriText = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        var warning = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush") };
        var devices = new TextBlock { TextWrapping = TextWrapping.Wrap };
        qr.Draw += (_, e) =>
        {
            e.DrawingSession.Clear(D2DColor.FromArgb(255, 255, 255, 255));
            if (matrix is null) return;
            float cell = Math.Min((float)qr.ActualWidth, (float)qr.ActualHeight) / matrix.GetLength(0);
            for (int y = 0; y < matrix.GetLength(0); y++) for (int x = 0; x < matrix.GetLength(1); x++)
                if (matrix[y, x]) e.DrawingSession.FillRectangle(x * cell, y * cell, cell, cell, D2DColor.FromArgb(255, 28, 28, 30));
        };
        void UpdateStatus(JsonObject value)
        {
            state = value;
            string host = LinkHost(state);
            string pin = state["pin"]?.GetValue<string>() ?? "------";
            int left = state["pairing_seconds_left"]?.GetValue<int>() ?? 0;
            info.Text = $"{host}  |  PIN {pin}  |  {left}s";
            string? uri = state["pairing_uri"]?.GetValue<string>();
            uriText.Text = uri ?? "Pairing QR is unavailable until a Tailscale address is ready.";
            matrix = uri is null ? null : NativeQrEncoder.Encode(uri);
            warning.Text = state["pairing_host_is_tailscale"]?.GetValue<bool>() == true
                ? "Pairing is open for new devices. Connections use the Tailscale network."
                : "A Tailscale address was not found. Start Tailscale before pairing a phone.";
            if (state["devices"] is JsonArray list)
                devices.Text = list.Count == 0 ? "No paired devices." : string.Join("\n", list.Select(d => d?["name"]?.GetValue<string>() ?? d?["device_id"]?.GetValue<string>() ?? "Paired device"));
            else devices.Text = "";
            qr.Invalidate();
        }
        UpdateStatus(state);
        content.Children.Add(qr);
        content.Children.Add(info);
        content.Children.Add(uriText);
        content.Children.Add(warning);
        content.Children.Add(devices);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        actions.Children.Add(_host.Button("Rotate PIN", async () => { _core.RotateLinkPin(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
        actions.Children.Add(_host.Button("Revoke devices", async () => { _core.RevokeLinkDevices(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
        actions.Children.Add(_host.Button("Stop Link", async () => { _core.StopLink(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
        content.Children.Add(actions);
        try { await new ContentDialog { RequestedTheme = Ui.Theme, Title = "AfterTake Link", Content = content, CloseButtonText = "Close", XamlRoot = _root.XamlRoot }.ShowAsync(); }
        finally { qr.RemoveFromVisualTree(); }
    }

    private static string LinkHost(JsonObject status) =>
        status["pairing_host"]?.GetValue<string>() ?? status["bind_host"]?.GetValue<string>() ?? "No network address";
}
