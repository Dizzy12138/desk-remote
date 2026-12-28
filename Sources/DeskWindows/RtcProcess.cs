using System.Diagnostics;
using System.Text;

namespace DeskWindows;

/// <summary>A running DeskRTC.exe with its three text streams.</summary>
internal sealed class RtcProcess(Process process, TextWriter input, TextReader output, TextReader diagnostics) : IRtcHelper
{
    internal static string Executable => Path.Combine(Installation.Components, Rtc.Helper);

    public TextWriter Input { get; } = input;
    public TextReader Output { get; } = output;
    public TextReader Diagnostics { get; } = diagnostics;

    /// <summary>Starts it in this user's session. The Windows service has its own launcher.</summary>
    internal static IRtcHelper Start(IReadOnlyDictionary<string, string> settings)
    {
        var info = new ProcessStartInfo(Executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            WorkingDirectory = Installation.Components
        };
        info.ArgumentList.Add("host");
        info.ArgumentList.Add("session");
        foreach (var (key, value) in settings) info.Environment[key] = value;
        var process = Process.Start(info) ?? throw new InvalidOperationException("无法启动串流组件。");
        return new RtcProcess(process, process.StandardInput, process.StandardOutput, process.StandardError);
    }

    public Task WaitForExitAsync(CancellationToken token) => process.WaitForExitAsync(token);

    public void Kill()
    {
        try { process.Kill(); }
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }

    public void Dispose()
    {
        foreach (IDisposable stream in new IDisposable[] { Input, Output, Diagnostics })
        {
            try { stream.Dispose(); }
            catch (Exception error) when (error is IOException or InvalidOperationException) { }
        }
        process.Dispose();
    }
}
