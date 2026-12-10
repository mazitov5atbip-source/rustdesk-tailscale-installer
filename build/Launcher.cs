using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("RustDesk + Tailscale")]
[assembly: AssemblyProduct("RustDesk + Tailscale")]
[assembly: AssemblyDescription("Установщик удалённого доступа: Tailscale + RustDesk")]
[assembly: AssemblyCompany("BaGG")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

// Однофайловый установщик: распаковывает payload.zip во
// %LOCALAPPDATA%\RemoteStack и запускает нужный .bat.
// Ключи:
//   --extract-only   только распаковать (для проверки), без пароля
//   --quiet          не открывать проводник при --extract-only
//   --uninstall      удалить RustDesk + Tailscale + сервер
// Остальные аргументы передаются в .bat без изменений.

static class Program
{
    // Подставляются сборкой: SHA-256 пароля и имя батника профиля.
    private const string PasswordSha256 = "__PASSWORD_SHA256__";
    private const string DefaultBat = "__DEFAULT_BAT__";

    [STAThread]
    static int Main(string[] args)
    {
        string dir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "RemoteStack");

        bool extractOnly = false;
        bool quiet = false;
        bool uninstall = false;
        var pass = new System.Collections.Generic.List<string>();
        foreach (var a in args)
        {
            if (string.Equals(a, "--extract-only", StringComparison.OrdinalIgnoreCase)) extractOnly = true;
            else if (string.Equals(a, "--quiet", StringComparison.OrdinalIgnoreCase)) quiet = true;
            else if (string.Equals(a, "--uninstall", StringComparison.OrdinalIgnoreCase)) uninstall = true;
            else pass.Add(a);
        }

        try
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
            Directory.CreateDirectory(dir);

            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
            {
                if (s == null) throw new Exception("payload.zip not found in exe");
                using (var ms = new MemoryStream())
                {
                    s.CopyTo(ms);
                    ms.Position = 0;
                    using (var za = new ZipArchive(ms, ZipArchiveMode.Read))
                    {
                        foreach (var e in za.Entries)
                        {
                            string target = Path.Combine(dir, e.FullName.Replace('/', Path.DirectorySeparatorChar));
                            if (string.IsNullOrEmpty(e.Name))
                            {
                                Directory.CreateDirectory(target);
                                continue;
                            }
                            string parent = Path.GetDirectoryName(target);
                            if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                            e.ExtractToFile(target, true);
                        }
                    }
                }
            }

            try
            {
                string exeDir = Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName);
                File.WriteAllText(Path.Combine(dir, "exedir.txt"), exeDir ?? "", new UTF8Encoding(false));
            }
            catch { }
        }
        catch (Exception ex)
        {
            MessageBox.Show("Не удалось распаковать файлы:\n" + ex.Message,
                "RustDesk + Tailscale", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        if (extractOnly)
        {
            if (!quiet) Process.Start("explorer.exe", "\"" + dir + "\"");
            return 0;
        }

        if (!CheckPassword()) return 2;

        string batName;
        if (uninstall) batName = "Uninstall-RemoteStack.bat";
        else if (string.IsNullOrEmpty(DefaultBat) || DefaultBat.StartsWith("__")) batName = "Install-Client.bat";
        else batName = DefaultBat;

        string bat = Path.Combine(dir, batName);
        if (!File.Exists(bat))
        {
            MessageBox.Show("Не найден " + bat, "RustDesk + Tailscale",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        string extra = pass.Count > 0 ? " " + string.Join(" ", pass.ToArray()) : "";
        var psi = new ProcessStartInfo("cmd.exe",
            "/c \"\"" + bat + "\"" + extra + "\"");
        psi.WorkingDirectory = dir;
        psi.UseShellExecute = true;
        Process.Start(psi);
        return 0;
    }

    static bool CheckPassword()
    {
        if (string.IsNullOrEmpty(PasswordSha256) || PasswordSha256.StartsWith("__")) return true;

        for (int attempt = 1; attempt <= 3; attempt++)
        {
            string hint = attempt == 1
                ? "Введите пароль для запуска установщика:"
                : "Неверный пароль. Попытка " + attempt + " из 3:";
            string entered = PromptPassword(hint);
            if (entered == null) return false;
            if (FixedEquals(Hash(entered), PasswordSha256)) return true;
        }

        MessageBox.Show("Пароль неверный. Установка отменена.",
            "RustDesk + Tailscale", MessageBoxButtons.OK, MessageBoxIcon.Error);
        return false;
    }

    static string PromptPassword(string hint)
    {
        using (var form = new Form())
        {
            form.Text = "RustDesk + Tailscale";
            form.FormBorderStyle = FormBorderStyle.FixedDialog;
            form.StartPosition = FormStartPosition.CenterScreen;
            form.MinimizeBox = false;
            form.MaximizeBox = false;
            form.TopMost = true;
            form.ClientSize = new System.Drawing.Size(380, 120);

            var label = new Label();
            label.Text = hint;
            label.SetBounds(12, 12, 356, 40);

            var box = new TextBox();
            box.UseSystemPasswordChar = true;
            box.SetBounds(12, 52, 356, 23);

            var ok = new Button();
            ok.Text = "OK";
            ok.DialogResult = DialogResult.OK;
            ok.SetBounds(212, 84, 75, 25);

            var cancel = new Button();
            cancel.Text = "Отмена";
            cancel.DialogResult = DialogResult.Cancel;
            cancel.SetBounds(293, 84, 75, 25);

            form.Controls.Add(label);
            form.Controls.Add(box);
            form.Controls.Add(ok);
            form.Controls.Add(cancel);
            form.AcceptButton = ok;
            form.CancelButton = cancel;
            form.Shown += delegate { box.Focus(); };

            return form.ShowDialog() == DialogResult.OK ? box.Text : null;
        }
    }

    static string Hash(string value)
    {
        using (var sha = System.Security.Cryptography.SHA256.Create())
        {
            byte[] bytes = sha.ComputeHash(Encoding.UTF8.GetBytes(value));
            var sb = new StringBuilder(bytes.Length * 2);
            foreach (byte b in bytes) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    static bool FixedEquals(string a, string b)
    {
        if (a == null || b == null || a.Length != b.Length) return false;
        int diff = 0;
        for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
        return diff == 0;
    }
}
