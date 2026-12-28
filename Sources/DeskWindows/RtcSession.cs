using System.Text.Json;

namespace DeskWindows;

/// <summary>Build switch for the 2.0 client (WebRTC). Set with <c>-p:DeskRtc2=true</c>; the Mac client has the same one.</summary>
internal static class Rtc
{
#if DESK_RTC2
    internal static bool Enabled => true;
#else
    internal static bool Enabled => false;
#endif
    internal const string Helper = "DeskRTC.exe";

    /// <summary>Settings for the media process. They hold no credentials.</summary>
    internal static Dictionary<string, string> Settings(IEnumerable<string>? stun, int? fileMb, Func<string> receiveDirectory)
    {
        var values = new Dictionary<string, string>();
        var servers = (stun ?? []).Where(s => s.StartsWith("stun:", StringComparison.Ordinal) && !s.Contains(',')).Take(4).ToArray();
        if (servers.Length > 0) values["DESK_STUN"] = string.Join(',', servers);
        if (fileMb is > 0)
        {
            values["DESK_FILE_MB"] = fileMb.Value.ToString();
            values["DESK_RECEIVE_DIR"] = receiveDirectory();
        }
        return values;
    }
}

internal sealed record RtcSignal(string Kind, string Value);
internal sealed record RtcReply(int Sent, RtcSignal[] Messages);

/// <summary>The media process (rtc-win) for one approved session. Closing <see cref="Input"/> ends it cleanly.</summary>
internal interface IRtcHelper : IDisposable
{
    TextWriter Input { get; }
    TextReader Output { get; }
    TextReader Diagnostics { get; }
    Task WaitForExitAsync(CancellationToken token);
    void Kill();
}

/// <summary>
/// Forwards signaling between the media process and the session mailbox on the server (server/src/routes/rtc.mjs),
/// until the viewer leaves, the process fails or the authorization is withdrawn.
/// </summary>
internal static class RtcSession
{
    internal const int SignalLimit = 65;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    internal delegate Task<RtcReply> Exchange(int sent, int after, IReadOnlyList<RtcSignal> messages, CancellationToken token);

    internal static async Task Run(Func<IRtcHelper> launch, Exchange exchange, Action<string> log, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var helper = launch();
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        string? failure = null;
        var outgoing = new List<RtcSignal>();
        bool connected = false;

        async Task ReadSignals()
        {
            while (await helper.Output.ReadLineAsync(CancellationToken.None).ConfigureAwait(false) is { } line)
            {
                var signal = JsonSerializer.Deserialize<RtcSignal>(line, Json);
                if (signal is not { Kind.Length: > 0, Value.Length: > 0 }) throw new InvalidDataException("串流组件返回了无效的协商数据。");
                lock (outgoing)
                {
                    if (outgoing.Count >= SignalLimit) throw new InvalidDataException("直连候选地址过多。");
                    outgoing.Add(signal);
                }
            }
        }
        async Task ReadDiagnostics()
        {
            while (await helper.Diagnostics.ReadLineAsync(CancellationToken.None).ConfigureAwait(false) is { } line)
            {
                if (line.StartsWith("ice=", StringComparison.Ordinal)) connected = true;
                // Status lines carry a time. A line without one is the reason the process gave up.
                if (line.Contains(" at_ms=", StringComparison.Ordinal)) log("rtc " + line);
                else failure = line;
            }
        }

        var signals = ReadSignals();
        var diagnostics = ReadDiagnostics();
        var exited = helper.WaitForExitAsync(CancellationToken.None);
        try
        {
            var relay = RelaySignals();
            await Task.WhenAny(relay, exited).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if (relay.IsCompleted) await relay.ConfigureAwait(false);
        }
        finally
        {
            stop.Cancel();
            await Finish(helper, exited).ConfigureAwait(false);
        }
        await diagnostics.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        if (failure is not null) throw new InvalidOperationException(Explain(failure));
        return;

        async Task RelaySignals()
        {
            int sent = 0, received = 0, failures = 0;
            long started = Environment.TickCount64;
            while (!exited.IsCompleted)
            {
                if (signals.IsFaulted) await signals.ConfigureAwait(false);
                RtcSignal[] batch;
                lock (outgoing) batch = outgoing.Skip(sent).ToArray();
                long elapsed = Environment.TickCount64 - started;
                // Addresses are exchanged once at the start. Afterwards the session authorization supervises the process.
                if (elapsed < 20_000 || batch.Length > 0)
                {
                    try
                    {
                        var reply = await exchange(sent, received, batch, stop.Token).ConfigureAwait(false);
                        if (reply.Sent != sent + batch.Length || received + reply.Messages.Length > SignalLimit)
                            throw new InvalidDataException("串流协商序号不一致。");
                        sent = reply.Sent;
                        foreach (var message in reply.Messages)
                        {
                            await helper.Input.WriteLineAsync(JsonSerializer.Serialize(message, Json)).ConfigureAwait(false);
                            received++;
                        }
                        if (reply.Messages.Length > 0) await helper.Input.FlushAsync(stop.Token).ConfigureAwait(false);
                        failures = 0;
                    }
                    catch (IOException) when (exited.Wait(1000)) { return; } // The process ended first; it says why.
                    catch (Exception error) when (HostAuthorization.Transient(error) && !stop.IsCancellationRequested && ++failures <= 3) { }
                }
                await Task.Delay(connected ? 500 : elapsed < 2000 ? 40 : 100, stop.Token).ConfigureAwait(false);
            }
        }
    }

    /// <summary>Lets the process release held keys and buttons, then makes sure it is gone.</summary>
    private static async Task Finish(IRtcHelper helper, Task exited)
    {
        try { helper.Input.Close(); }
        catch (Exception error) when (error is IOException or ObjectDisposedException or InvalidOperationException) { }
        try { await exited.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false); }
        catch (TimeoutException) { helper.Kill(); }
    }

    internal static string Explain(string failure) => failure switch
    {
        "P2P failed" => "两端网络无法直连。请检查代理、防火墙是否限制 UDP，或换用手机热点重试。",
        "connection lost" => "与对方的直连已中断，请重新连接。",
        _ when failure.StartsWith("capture", StringComparison.Ordinal) => "无法采集本机画面。请确认显示器已连接且显卡驱动正常。",
        _ => "直连串流已停止，请重新连接。"
    };
}
