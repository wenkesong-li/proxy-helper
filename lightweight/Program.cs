using System;
using System.IO;
using System.Text;
using System.Reflection;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

class Launcher {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBox(IntPtr h, string text, string title, uint flags);

    [STAThread]
    static int Main(string[] args) {
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ProxyHelper");
        bool launchChatGpt = Array.IndexOf(args, "--chatgpt") >= 0;
        try {
            string mvid = Assembly.GetExecutingAssembly().ManifestModule.ModuleVersionId.ToString("N");
            string dir = Path.Combine(root, "Lightweight", mvid);
            Directory.CreateDirectory(dir);

            string self = Assembly.GetExecutingAssembly().Location;
            string stable = Path.Combine(dir, "ProxyHelper.exe");
            if (!string.Equals(self, stable, StringComparison.OrdinalIgnoreCase) && !File.Exists(stable)) {
                File.Copy(self, stable, false);
            }

            foreach (string name in new[] { "ProxyHelper.ps1", "ProxyHelper.ico", "ChatGPT-Green.ico" }) {
                string file = Path.Combine(dir, name);
                if (File.Exists(file)) continue;
                using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(name)) {
                    if (stream == null) throw new FileNotFoundException("缺少内嵌资源: " + name);
                    if (name.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase)) {
                        using (StreamReader reader = new StreamReader(stream, Encoding.UTF8, true)) {
                            File.WriteAllText(file, reader.ReadToEnd(), new UTF8Encoding(true));
                        }
                    } else {
                        using (FileStream output = File.Create(file)) {
                            stream.CopyTo(output);
                        }
                    }
                }
            }

            string scriptPath = Path.Combine(dir, "ProxyHelper.ps1").Replace("'", "''");
            string dirEscaped = dir.Replace("'", "''");
            string stableEscaped = stable.Replace("'", "''");
            string command = "& { $p='" + scriptPath + "'; & ([ScriptBlock]::Create([IO.File]::ReadAllText($p,[Text.Encoding]::UTF8))) -RuntimeDirectory '" + dirEscaped + "' -HelperExe '" + stableEscaped + "'" + (launchChatGpt ? " -LaunchChatGPT" : "") + " }";

            string psExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell", "v1.0", "powershell.exe");
            ProcessStartInfo start = new ProcessStartInfo(psExe);
            start.Arguments = "-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command));
            start.UseShellExecute = false;
            start.CreateNoWindow = true;

            // 修复：--chatgpt 单次启动模式不重定向标准流管道，防止子进程继承句柄导致启动器永久挂起
            if (launchChatGpt) {
                using (Process process = Process.Start(start)) {
                    process.WaitForExit(15000);
                    return process.HasExited ? process.ExitCode : 0;
                }
            }

            start.RedirectStandardError = true;
            start.RedirectStandardOutput = true;
            using (Process process = Process.Start(start)) {
                Task<string> error = process.StandardError.ReadToEndAsync();
                Task<string> output = process.StandardOutput.ReadToEndAsync();
                process.WaitForExit();
                Task.WaitAll(new Task[] { error, output }, 1500);
                string errText = error.IsCompleted ? error.Result : "";
                string outText = output.IsCompleted ? output.Result : "";
                string details = (errText + Environment.NewLine + outText).Trim();
                if (process.ExitCode != 0 || details.Length > 0) {
                    File.WriteAllText(Path.Combine(root, "last-startup.log"), DateTime.Now.ToString("s") + " Exit=" + process.ExitCode + Environment.NewLine + details);
                }
                if (process.ExitCode != 0) {
                    MessageBox(IntPtr.Zero, details.Length > 0 ? details : "未知错误，请检查 last-startup.log", "代理配置助手启动失败", 16);
                }
                return process.ExitCode;
            }
        } catch (Exception e) {
            try {
                Directory.CreateDirectory(root);
                File.WriteAllText(Path.Combine(root, "last-startup.log"), e.ToString());
            } catch {}
            MessageBox(IntPtr.Zero, e.Message, "代理配置助手", 16);
            return 1;
        }
    }
}
