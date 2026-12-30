using System.Diagnostics;
using System.IO.Pipes;

namespace RdpViewBridge;

// Started by Chrome in the signed-in user's session. Forward Chrome's length-prefixed
// messages intact. Exit on either disconnect to give the next phone a clean stream.
internal static class ChromeHost
{
    internal static readonly string PipeName = $"RDPView.Relay.{Process.GetCurrentProcess().SessionId}";

    internal static async Task<int> Run()
    {
        try
        {
            using var pipe = new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1,
                PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            await pipe.WaitForConnectionAsync();
            var toChrome = pipe.CopyToAsync(Console.OpenStandardOutput());
            var fromChrome = Task.Run(() => Console.OpenStandardInput().CopyTo(pipe));
            await Task.WhenAny(toChrome, fromChrome);
            return 0;
        }
        catch (IOException) { return 1; }
    }
}
