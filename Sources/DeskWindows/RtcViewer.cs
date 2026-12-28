#if DESK_RTC2
using System.Net;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace DeskWindows;

/// <summary>One remote desktop to show. <c>Name</c> and the rest are plain display data; there is no credential here.</summary>
internal sealed record RtcView(string Lease, string Name, string[] Stun, int FileMB);

/// <summary>
/// The window that shows and controls the other computer. It runs the viewer of the web page (server/web/panel.js) from
/// this program's own resources in WebView2, which is part of Windows. The page can reach nothing but those files and
/// the signaling mailbox of this one session, which this class forwards.
/// </summary>
internal sealed class RtcViewer : Form
{
    private const string Origin = "https://viewer.desk.invalid";
    private static readonly Dictionary<string, (string Resource, string Type)> Files = new()
    {
        ["/"] = ("index.html", "text/html; charset=utf-8"),
        ["/app.js"] = ("app.js", "text/javascript; charset=utf-8"),
        ["/panel.js"] = ("panel.js", "text/javascript; charset=utf-8"),
        ["/viewer.js"] = ("viewer.js", "text/javascript; charset=utf-8"),
        ["/files.js"] = ("files.js", "text/javascript; charset=utf-8"),
        ["/sound.js"] = ("sound.js", "text/javascript; charset=utf-8"),
        ["/style.css"] = ("style.css", "text/css; charset=utf-8"),
    };

    private readonly RtcView view;
    private readonly RtcSession.Exchange exchange;
    private readonly WebView2 web = new() { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.FromArgb(12, 17, 29) };
    private readonly CancellationTokenSource stop = new();
    private readonly TaskCompletionSource<string?> ended = new();
    private FormWindowState restore;
    private bool closing;

    /// <summary>Completes when the session view has ended, with a message for the person if there is one.</summary>
    internal Task<string?> Ended => ended.Task;

    /// <summary>Raised once, when the first picture is visible.</summary>
    internal event Action? Pictured;

    /// <summary>False on the rare PC whose WebView2 runtime was removed; the browser page works there instead.</summary>
    internal static bool Available
    {
        get
        {
            try { return !string.IsNullOrEmpty(CoreWebView2Environment.GetAvailableBrowserVersionString()); }
            catch (WebView2RuntimeNotFoundException) { return false; }
        }
    }

    internal RtcViewer(RtcView view, RtcSession.Exchange exchange)
    {
        this.view = view;
        this.exchange = exchange;
        Text = $"{view.Name} · Desk Remote";
        AutoScaleMode = AutoScaleMode.Dpi;
        StartPosition = FormStartPosition.CenterScreen;
        var area = Screen.FromPoint(Cursor.Position).WorkingArea;
        ClientSize = new Size(area.Width * 4 / 5, area.Height * 4 / 5);
        MinimumSize = new Size(480, 360);
        BackColor = Color.FromArgb(12, 17, 29);
        Controls.Add(web);
        FormClosing += OnClosing;
    }

    /// <summary>Loads the viewer. <paramref name="dataFolder"/> holds the browser component's own cache.</summary>
    internal async Task Open(string dataFolder)
    {
        // Without mDNS names two devices in one network find each other also where multicast is blocked.
        var options = new CoreWebView2EnvironmentOptions(
            "--disable-features=WebRtcHideLocalIpsWithMdns --autoplay-policy=no-user-gesture-required");
        var environment = await CoreWebView2Environment.CreateAsync(null, dataFolder, options);
        var profile = environment.CreateCoreWebView2ControllerOptions();
        profile.IsInPrivateModeEnabled = true;
        await web.EnsureCoreWebView2Async(environment, profile);
        var core = web.CoreWebView2;
        core.Settings.AreDevToolsEnabled = false;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.AreBrowserAcceleratorKeysEnabled = false; // F5, Ctrl+P and the like belong to the remote computer.
        core.Settings.IsZoomControlEnabled = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.IsSwipeNavigationEnabled = false;
        core.Settings.AreHostObjectsAllowed = false;
        core.NavigationStarting += (_, args) => args.Cancel = args.Uri != Origin + "/";
        core.NewWindowRequested += (_, args) => args.Handled = true;
        core.PermissionRequested += (_, args) => args.State = CoreWebView2PermissionState.Deny;
        core.DownloadStarting += (_, args) => args.Cancel = true;
        core.ContainsFullScreenElementChanged += (_, _) => FullScreen(core.ContainsFullScreenElement);
        core.ProcessFailed += (_, args) =>
        {
            if (args.ProcessFailedKind is CoreWebView2ProcessFailedKind.BrowserProcessExited
                or CoreWebView2ProcessFailedKind.RenderProcessExited)
                Finish("画面组件意外退出，请重新连接。");
        };
        core.WebMessageReceived += (_, args) =>
        {
            using var message = JsonDocument.Parse(args.WebMessageAsJson);
            var root = message.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("kind", out var kind)) return;
            if (kind.ValueEquals("picture")) Pictured?.Invoke();
            if (kind.ValueEquals("end"))
                Finish(root.TryGetProperty("message", out var text) ? text.GetString() : null);
        };
        core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All, CoreWebView2WebResourceRequestSourceKinds.All);
        core.WebResourceRequested += Serve;
        core.Navigate(Origin + "/");
    }

    private async void Serve(object? sender, CoreWebView2WebResourceRequestedEventArgs args)
    {
        var environment = web.CoreWebView2.Environment;
        CoreWebView2WebResourceResponse Reply(int status, string type, Stream? body) =>
            environment.CreateWebResourceResponse(body, status, ((HttpStatusCode)status).ToString(),
                $"Content-Type: {type}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" +
                "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'");
        CoreWebView2WebResourceResponse JsonReply(int status, object value) =>
            Reply(status, "application/json", new MemoryStream(JsonSerializer.SerializeToUtf8Bytes(value, JsonOptions)));

        string path = args.Request.Uri.StartsWith(Origin + "/", StringComparison.Ordinal) ? args.Request.Uri[Origin.Length..] : "";
        if (args.Request.Method == "GET" && Files.TryGetValue(path, out var file))
        {
            args.Response = Reply(200, file.Type, Assembly.GetExecutingAssembly().GetManifestResourceStream("Desk.Viewer." + file.Resource));
            return;
        }
        if (args.Request.Method == "GET" && path == "/session.json")
        {
            args.Response = JsonReply(200, new { lease = view.Lease, name = view.Name, stun = view.Stun, fileMB = view.FileMB });
            return;
        }
        if (args.Request.Method != "POST" || path != $"/v1/controller/sessions/{view.Lease}/rtc")
        {
            args.Response = Reply(404, "text/plain", null);
            return;
        }
        using var deferral = args.GetDeferral();
        try
        {
            // The request stream belongs to this thread, so it must be read without leaving it.
            using var content = new MemoryStream();
            args.Request.Content.CopyTo(content);
            var body = JsonSerializer.Deserialize<Mail>(content.ToArray(), JsonOptions) ?? throw new JsonException();
            var reply = await exchange(body.Offset, body.After, body.Messages, stop.Token);
            args.Response = JsonReply(200, reply);
        }
        catch (DeskApiException error) { args.Response = JsonReply(error.StatusCode, new { message = error.Message }); }
        // Anything else is a lost request, which the page retries.
        catch (Exception error)
        {
            if (!stop.IsCancellationRequested) SessionGuard.Log($"viewer signaling: {error.GetType().Name} {error.Message}");
            args.Response = Reply(502, "text/plain", null);
        }
    }

    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private sealed record Mail(int Offset, int After, RtcSignal[] Messages);

    private void FullScreen(bool on)
    {
        if (on)
        {
            restore = WindowState;
            // A maximized window has to leave that state before the border goes, or the taskbar stays visible.
            WindowState = FormWindowState.Normal;
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Maximized;
        }
        else
        {
            FormBorderStyle = FormBorderStyle.Sizable;
            WindowState = restore;
        }
    }

    private void OnClosing(object? sender, FormClosingEventArgs args)
    {
        if (closing) return;
        closing = true;
        // The page ends the connection and answers with "end", which closes the window.
        args.Cancel = true;
        Hide();
        try { web.CoreWebView2?.PostWebMessageAsString("close"); }
        catch (InvalidOperationException) { }
        _ = CloseSoon();
    }

    private async Task CloseSoon()
    {
        await Task.WhenAny(ended.Task, Task.Delay(800));
        Finish(null);
    }

    /// <summary>Ends the view from the app's side, for example when the session was revoked.</summary>
    internal void End()
    {
        if (!IsDisposed && !ended.Task.IsCompleted) Close();
    }

    private void Finish(string? message)
    {
        closing = true;
        if (!ended.TrySetResult(message)) return;
        stop.Cancel();
        // Not inside a WebView2 event handler, which must return before the control is disposed.
        BeginInvoke(Dispose);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            ended.TrySetResult(null);
            web.Dispose();
        }
        base.Dispose(disposing);
    }
}
#endif
