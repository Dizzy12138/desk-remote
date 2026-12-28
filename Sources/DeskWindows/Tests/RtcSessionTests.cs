using Xunit;
using System.Threading.Channels;

namespace DeskWindows.Tests;

public class RtcSessionTests
{
    private sealed class LineReader : TextReader
    {
        internal readonly Channel<string> Lines = Channel.CreateUnbounded<string>();
        public override async ValueTask<string?> ReadLineAsync(CancellationToken token)
        {
            try { return await Lines.Reader.ReadAsync(token); }
            catch (ChannelClosedException) { return null; }
        }
    }

    private sealed class LineWriter(Action closed) : StringWriter
    {
        internal readonly List<string> Lines = [];
        public override Task WriteLineAsync(string? value) { lock (Lines) Lines.Add(value!); return Task.CompletedTask; }
        public override Task FlushAsync(CancellationToken token) => Task.CompletedTask;
        public override void Close() => closed();
    }

    private sealed class FakeHelper : IRtcHelper
    {
        private readonly TaskCompletionSource exit = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly LineReader Out = new(), Err = new();
        internal readonly LineWriter In;
        internal bool Killed, Stubborn, Disposed;
        internal FakeHelper() => In = new LineWriter(() => { if (!Stubborn) Exit(); });
        public TextWriter Input => In;
        public TextReader Output => Out;
        public TextReader Diagnostics => Err;
        public Task WaitForExitAsync(CancellationToken token) => exit.Task;
        public void Kill() { Killed = true; Exit(); }
        public void Dispose() => Disposed = true;
        internal void Exit()
        {
            Out.Lines.Writer.TryComplete();
            Err.Lines.Writer.TryComplete();
            exit.TrySetResult();
        }
    }

    private static RtcSession.Exchange Mailbox(List<RtcSignal> stored, params RtcSignal[] replies) => (sent, after, messages, _) =>
    {
        lock (stored)
        {
            Assert.Equal(stored.Count, sent);
            stored.AddRange(messages);
            return Task.FromResult(new RtcReply(stored.Count, stored.Count > 0 ? replies.Skip(after).ToArray() : []));
        }
    };

    private static async Task Until(Func<bool> check)
    {
        for (int i = 0; i < 200 && !check(); i++) await Task.Delay(20);
        Assert.True(check());
    }

    [Fact]
    public async Task ForwardsSignalsBothWaysInOrderAndEndsWithTheProcess()
    {
        var helper = new FakeHelper();
        var stored = new List<RtcSignal>();
        var run = RtcSession.Run(() => helper, Mailbox(stored, new("answer", "sdp"), new("ice", "candidate:1")), _ => { }, default);
        helper.Out.Lines.Writer.TryWrite("""{"kind":"offer","value":"v=0"}""");
        helper.Out.Lines.Writer.TryWrite("""{"kind":"ice","value":"candidate:9"}""");
        await Until(() => stored.Count == 2 && helper.In.Lines.Count == 2);
        Assert.Equal(["offer", "ice"], stored.Select(s => s.Kind));
        Assert.Equal("""{"kind":"answer","value":"sdp"}""", helper.In.Lines[0]);
        helper.Err.Lines.Writer.TryWrite("closed at_ms=900");
        helper.Exit();
        await run.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(helper.Disposed);
        Assert.False(helper.Killed);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task WithdrawnAuthorizationEndsTheProcess(bool stubborn)
    {
        var helper = new FakeHelper { Stubborn = stubborn };
        using var stop = new CancellationTokenSource();
        var run = RtcSession.Run(() => helper, Mailbox([]), _ => { }, stop.Token);
        await Task.Delay(60);
        stop.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Equal(stubborn, helper.Killed);
        Assert.True(helper.Disposed);
    }

    [Fact]
    public async Task ReportsWhyTheProcessGaveUp()
    {
        var helper = new FakeHelper();
        var run = RtcSession.Run(() => helper, Mailbox([]), _ => { }, default);
        helper.Err.Lines.Writer.TryWrite("encoder=software at_ms=3");
        helper.Err.Lines.Writer.TryWrite("P2P failed");
        helper.Exit();
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => run.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Contains("UDP", error.Message);
    }

    [Fact]
    public async Task AFinalServerAnswerEndsTheSessionButALostRequestDoesNot()
    {
        var helper = new FakeHelper();
        int calls = 0;
        var run = RtcSession.Run(() => helper, (sent, after, messages, token) => ++calls switch
        {
            1 or 2 => throw new HttpRequestException("offline"),
            < 5 => Task.FromResult(new RtcReply(sent, [])),
            _ => throw new DeskApiException("会话已结束", 410)
        }, _ => { }, default);
        await Assert.ThrowsAsync<DeskApiException>(() => run.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Equal(5, calls);
        Assert.True(helper.Disposed);
    }

    [Fact]
    public async Task RejectsMalformedAndExcessiveSignals()
    {
        foreach (int count in new[] { 1, RtcSession.SignalLimit + 1 })
        {
            var helper = new FakeHelper();
            var run = RtcSession.Run(() => helper, Mailbox([]), _ => { }, default);
            for (int i = 0; i < count; i++)
                helper.Out.Lines.Writer.TryWrite(count == 1 ? "{}" : """{"kind":"ice","value":"x"}""");
            await Assert.ThrowsAsync<InvalidDataException>(() => run.WaitAsync(TimeSpan.FromSeconds(5)));
        }
    }

    [Fact]
    public void SettingsCarryOnlyStunAndTheReceiveFolder()
    {
        var none = Rtc.Settings(null, 0, () => throw new InvalidOperationException());
        Assert.Empty(none);
        var all = Rtc.Settings(["stun:a.example:3478", "turn:b", "stun:x,y"], 50, () => "C:\\Files");
        Assert.Equal("stun:a.example:3478", all["DESK_STUN"]);
        Assert.Equal("50", all["DESK_FILE_MB"]);
        Assert.Equal("C:\\Files", all["DESK_RECEIVE_DIR"]);
    }
}
