// Windows GUI 入口。仅负责从入口所在目录启动一次 pythonw，不管理服务或浏览器。
using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;
using System.Reflection;

[assembly: AssemblyTitle("砺儒云课堂助手")]
[assembly: AssemblyProduct("砺儒云课堂助手")]

internal static class Launcher
{
    private static string SourcePython()
    {
        foreach (string part in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';'))
        {
            string folder = part.Trim().Trim('"');
            if (folder.Length < 3 || folder[1] != ':' || (folder[2] != '\\' && folder[2] != '/'))
                continue;
            string path = Path.Combine(folder, "pythonw.exe");
            if (File.Exists(path)) return path;
        }
        throw new FileNotFoundException("源码版需要 Python 3.13 或 3.14，请检查 PATH 中的 pythonw.exe。");
    }

    [STAThread]
    private static int Main()
    {
        try
        {
            string home = AppDomain.CurrentDomain.BaseDirectory;
            string portable = Path.Combine(home, "程序文件", "核心程序");
            string source = Path.Combine(home, "脚本");
            bool bundled = Directory.Exists(Path.Combine(home, "程序文件"));
            if (bundled && File.Exists(Path.Combine(source, "webui.py")))
                throw new IOException("同一目录中有两套程序，请分开存放源码和 Windows 版。");
            string app = bundled ? portable : source;
            string script = Path.Combine(app, "webui.py");
            if (!File.Exists(script))
                throw new FileNotFoundException("找不到 webui.py，请将整个压缩包解压到新文件夹。");
            string python = Path.Combine(app, "runtime", "python", "pythonw.exe");
            if (!File.Exists(python))
            {
                if (bundled) throw new FileNotFoundException("缺少随附的 Python，请重新完整解压 Windows 版。");
                python = SourcePython();
            }
            var start = new ProcessStartInfo(python, "-B -E -s -X utf8 \"" + script + "\"") {
                UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = app
            };
            using (Process child = Process.Start(start))
            {
                if (child.WaitForExit(1500) && child.ExitCode != 0)
                    throw new IOException("控制台未能启动，请检查 Python 版本和程序文件是否完整。");
            }
            return 0;
        }
        catch (Exception ex)
        {
            MessageBox.Show(ex.Message, "砺儒云课堂助手", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
    }
}
