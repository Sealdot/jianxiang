using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using System.Xml.Linq;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("Jianxiang.Tests")]
[assembly: AssemblyTitle("Jianxiang")]
[assembly: AssemblyProduct("Jianxiang for Windows")]
[assembly: AssemblyVersion("4.3.0.0")]
[assembly: AssemblyFileVersion("4.3.0.0")]

namespace Jianxiang
{
    internal static class App
    {
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

        [STAThread]
        static void Main()
        {
            SetProcessDPIAware();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            string folder = Path.Combine(Environment.GetFolderPath(
                Environment.SpecialFolder.LocalApplicationData), "Jianxiang", "Windows");
            try
            {
                using (var notebook = new Notebook(folder))
                using (var window = new NotebookWindow(notebook)) Application.Run(window);
            }
            catch (Exception error)
            {
                MessageBox.Show("Could not open your notebook. Close other copies of Jianxiang and check the library.\n\n"
                    + error.Message, "Jianxiang", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }
    }

    internal sealed class NotebookWindow : Form
    {
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr icon);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr wParam, string lParam);

        static readonly Color Ink = Color.FromArgb(28, 48, 46);
        static readonly Color Pine = Color.FromArgb(24, 99, 82);
        static readonly Color Muted = Color.FromArgb(79, 100, 97);
        static readonly Color Line = Color.FromArgb(206, 218, 210);
        static readonly Color Paper = Color.FromArgb(248, 249, 245);
        static readonly Color Rail = Color.FromArgb(236, 241, 234);
        static readonly Color Active = Color.FromArgb(209, 230, 218);
        readonly Font title = new Font("Georgia", 18, FontStyle.Bold);
        readonly Font heading = new Font("Segoe UI Semibold", 14);
        readonly Font normal = new Font("Segoe UI", 10);
        readonly Font body = new Font("Segoe UI", 11);
        readonly Font strong = new Font("Segoe UI Semibold", 10);
        readonly Font small = new Font("Segoe UI", 9);
        readonly Notebook book;
        readonly float scale;
        int railWidth, width, height;
        string attached;
        XElement selected;
        Notebook.Hit connection;
        bool loading;
        readonly Dictionary<string, string> drafts = new Dictionary<string, string>();

        internal readonly TextBox Query, Draft, Url, Extra;
        internal readonly ListBox Timeline;
        internal readonly RichTextBox Detail;
        readonly Button backup, restore, file, remove, save, copyLink, export, add, related;
        readonly Label noteCount, filename, status, section, noMatches;
        readonly Dictionary<string, int> variants = new Dictionary<string, int>();

        internal NotebookWindow(Notebook library)
        {
            book = library;
            Text = "Jianxiang";
            using (var tile = new Bitmap(32, 32))
            using (var g = Graphics.FromImage(tile))
            using (var stripe = new Pen(Color.FromArgb(245, 223, 166), 2))
            {
                g.Clear(Pine);
                g.DrawLine(stripe, 7, 0, 7, 32);
                g.DrawLine(stripe, 13, 10, 26, 10);
                g.DrawLine(stripe, 13, 16, 22, 16);
                IntPtr handle = tile.GetHicon();
                try { Icon = (Icon)Icon.FromHandle(handle).Clone(); }
                finally { DestroyIcon(handle); }
            }
            BackColor = Paper;
            Font = normal;
            AutoScaleMode = AutoScaleMode.None;
            StartPosition = FormStartPosition.CenterScreen;
            DoubleBuffered = true;
            KeyPreview = true;
            using (var g = CreateGraphics()) scale = Math.Max(1f, g.DpiX / 96f);
            MinimumSize = SizeFromClientSize(new Size(Px(824), Px(542)));
            Size available = SystemInformation.WorkingArea.Size;
            Size ideal = SizeFromClientSize(new Size(Px(1060), Px(720)));
            Size = new Size(Math.Min(ideal.Width, available.Width), Math.Min(ideal.Height, available.Height));

            Query = Box("Search notes, links and files", false);
            noteCount = Caption("", Rail);
            Timeline = new ListBox { BorderStyle = BorderStyle.None, BackColor = Rail,
                DrawMode = DrawMode.OwnerDrawFixed, ItemHeight = Px(69), IntegralHeight = false,
                AccessibleName = "Timeline" };
            Controls.Add(Timeline);
            Timeline.DrawItem += DrawRow;
            Timeline.SelectedIndexChanged += delegate { if (!loading) DisplayNote(); };
            noMatches = Caption("", Rail);
            noMatches.TextAlign = ContentAlignment.TopLeft;
            backup = ActionButton("Back up...", false, Backup);
            restore = ActionButton("Restore...", false, Restore);
            Draft = Box("Write a thought, paste a link or quote a passage", true);
            Url = Box("Optional web link", false);
            file = ActionButton("Attach file...", false, Attach);
            filename = Caption("", Paper);
            remove = ActionButton("Remove", false, delegate { SetFile(null); });
            save = ActionButton("Save note", true, SaveNote);
            section = Caption("Notebook", Paper);
            section.Font = heading;
            section.ForeColor = Ink;
            copyLink = ActionButton("Copy link", false, delegate {
                Clipboard.SetText(selected.Element("link").Value);
                Say("Link copied.");
            });
            export = ActionButton("Save file...", false, Export);
            related = ActionButton("Same book", false, delegate {
                if (connection == null) Query.Text = BookTitle(selected);
                else
                {
                    var destination = connection;
                    Query.Text = destination.Term;
                    for (int i = 0; i < Timeline.Items.Count; i++)
                        if (((Row)Timeline.Items[i]).Note == destination.Note) { Timeline.SelectedIndex = i; break; }
                }
            });
            Detail = new RichTextBox { BackColor = Color.White, ForeColor = Ink, ReadOnly = true, HideSelection = false,
                BorderStyle = BorderStyle.None, DetectUrls = false, Font = body, TabStop = true,
                AccessibleName = "Original note and follow-ups", ScrollBars = RichTextBoxScrollBars.Vertical };
            Controls.Add(Detail);
            Extra = Box("Add a follow-up without editing the original", true);
            add = ActionButton("Add", true, AppendNote);
            status = Caption("", Paper);
            Query.TextChanged += delegate { if (!loading) Reload(null); };
            SetFile(null);
            Reload(null);
            Say("Stored locally on this PC.");
            LayoutView();
            Shown += delegate { Draft.Focus(); };
        }

        int Px(int value) { return (int)Math.Round(value * scale); }

        TextBox Box(string cue, bool multiline)
        {
            var box = new TextBox { AccessibleName = cue, BorderStyle = BorderStyle.None,
                Font = multiline ? body : normal, Multiline = multiline, AcceptsReturn = multiline,
                ScrollBars = multiline ? ScrollBars.Vertical : ScrollBars.None,
                BackColor = Color.White, ForeColor = Ink, MaxLength = multiline ? 1000000 : 4096 };
            // Windows cue banners work only for single-line edits.
            if (multiline)
            {
                var hint = new Label { Text = cue, ForeColor = Muted, BackColor = Color.White,
                    Font = normal, AutoEllipsis = true, Height = Px(24), Dock = DockStyle.Top };
                box.Controls.Add(hint);
                hint.Click += delegate { box.Focus(); };
                Action show = delegate { hint.Visible = !box.Focused && box.TextLength == 0; };
                box.GotFocus += delegate { show(); };
                box.LostFocus += delegate { show(); };
                box.TextChanged += delegate { show(); };
            }
            else box.HandleCreated += delegate { SendMessage(box.Handle, 0x1501, (IntPtr)1, cue); };
            Controls.Add(box);
            return box;
        }

        Label Caption(string text, Color back)
        {
            var c = new Label { Text = text, Font = small, BackColor = back, ForeColor = Muted,
                AutoEllipsis = true, TextAlign = ContentAlignment.MiddleLeft, UseMnemonic = false };
            Controls.Add(c);
            return c;
        }

        Button ActionButton(string label, bool primary, Action run)
        {
            var b = new Button { Text = label, Font = strong, FlatStyle = FlatStyle.Flat,
                Cursor = Cursors.Hand, BackColor = primary ? Pine : Color.White,
                ForeColor = primary ? Color.White : Ink, UseVisualStyleBackColor = false };
            b.FlatAppearance.BorderColor = primary ? Pine : Line;
            b.FlatAppearance.MouseOverBackColor = primary ? Color.FromArgb(18, 82, 68) : Active;
            b.Click += delegate { Attempt(run); };
            Controls.Add(b);
            return b;
        }

        void Put(Control c, int x, int y, int w, int h)
        {
            c.SetBounds(Px(x), Px(y), Px(w), Px(h));
        }

        void LayoutView()
        {
            if (status == null || WindowState == FormWindowState.Minimized) return;
            width = (int)(ClientSize.Width / scale);
            height = (int)(ClientSize.Height / scale);
            railWidth = Math.Max(266, Math.Min(360, width * 30 / 100));
            int l = railWidth + 28, r = width - 28, span = r - l;
            SuspendLayout();
            Put(Query, 32, 99, railWidth - 64, 25);
            Put(noteCount, 22, 142, railWidth - 44, 24);
            Put(Timeline, 12, 172, railWidth - 24, height - 248);
            Put(noMatches, 23, 188, railWidth - 46, 100);
            Put(backup, 20, height - 56, (railWidth - 48) / 2, 36);
            Put(restore, railWidth / 2 + 4, height - 56, (railWidth - 48) / 2, 36);
            Put(Draft, l + 14, 79, span - 28, 76);
            Put(Url, l + 14, 176, span - 28, 24);
            Put(file, l, 217, 113, 35);
            Put(filename, l + 124, 217, span - 334, 35);
            Put(remove, r - 204, 217, 84, 35);
            Put(save, r - 110, 217, 110, 35);
            Put(section, l, 278, span - 312, 37);
            Put(related, r - 306, 278, 102, 34);
            Put(copyLink, r - 195, 278, 91, 34);
            Put(export, r - 95, 278, 95, 34);
            Put(Detail, l + 14, 338, span - 28, height - 468);
            Put(Extra, l + 12, height - 96, span - 119, 47);
            Put(add, r - 84, height - 105, 84, 65);
            Put(status, l, height - 36, span, 30);
            ResumeLayout();
            Invalidate();
        }

        protected override void OnResize(EventArgs e) { base.OnResize(e); LayoutView(); }

        void PaperBox(Graphics g, int x, int y, int w, int h)
        {
            var r = new Rectangle(Px(x), Px(y), Px(w), Px(h));
            g.FillRectangle(Brushes.White, r);
            using (var pen = new Pen(Line)) g.DrawRectangle(pen, r);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            var g = e.Graphics;
            using (var b = new SolidBrush(Rail)) g.FillRectangle(b, 0, 0, Px(railWidth), ClientSize.Height);
            using (var b = new SolidBrush(Pine)) g.FillRectangle(b, Px(23), Px(27), Px(30), Px(36));
            using (var pen = new Pen(Color.FromArgb(245, 223, 166), Px(2)))
            {
                g.DrawLine(pen, Px(30), Px(28), Px(30), Px(62));
                g.DrawLine(pen, Px(36), Px(38), Px(47), Px(38));
                g.DrawLine(pen, Px(36), Px(44), Px(44), Px(44));
            }
            TextRenderer.DrawText(g, "Jianxiang", title, new Point(Px(63), Px(17)), Ink);
            TextRenderer.DrawText(g, "Local notebook   /   4.3.0", small, new Point(Px(66), Px(52)), Muted);
            PaperBox(g, 20, 88, railWidth - 40, 41);
            int l = railWidth + 28, span = width - l - 28;
            TextRenderer.DrawText(g, "Quick capture", heading, new Point(Px(l - 3), Px(22)), Ink);
            TextRenderer.DrawText(g, "Ctrl+Enter to save", small, new Rectangle(Px(l), Px(24), Px(span), Px(26)),
                Muted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
            PaperBox(g, l, 64, span, 142);
            PaperBox(g, l, 324, span, height - 441);
            PaperBox(g, l, height - 105, span - 95, 65);
            using (var pen = new Pen(Line))
            {
                g.DrawLine(pen, Px(railWidth), 0, Px(railWidth), ClientSize.Height);
                g.DrawLine(pen, Px(l + 1), Px(165), Px(width - 29), Px(165));
                g.DrawLine(pen, Px(l), Px(265), Px(width - 28), Px(265));
            }
        }

        static string BookTitle(XElement n)
        {
            var titles = Regex.Matches(n.Element("text").Value, "《[^《》\\r\\n]{1,120}》")
                .Cast<Match>().Select(m => m.Value).Distinct().Take(2).ToList();
            return titles.Count == 1 ? titles[0] : "";
        }

        sealed class Row
        {
            public Notebook.Hit Hit;
            public XElement Note;
            public string Title, Info;
            public override string ToString() { return Title; }
        }

        void DrawRow(object sender, DrawItemEventArgs e)
        {
            if (e.Index < 0 || e.Index >= Timeline.Items.Count) return;
            var row = (Row)Timeline.Items[e.Index];
            var b = e.Bounds;
            bool active = (e.State & DrawItemState.Selected) != 0;
            using (var brush = new SolidBrush(active ? Active : Rail)) e.Graphics.FillRectangle(brush, b);
            if (active) using (var brush = new SolidBrush(Pine))
                e.Graphics.FillRectangle(brush, b.Left, b.Top, Px(3), b.Height);
            var flags = TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis;
            TextRenderer.DrawText(e.Graphics, row.Title, strong,
                new Rectangle(b.Left + Px(11), b.Top + Px(10), b.Width - Px(22), Px(24)), Ink, flags);
            TextRenderer.DrawText(e.Graphics, row.Info, small,
                new Rectangle(b.Left + Px(11), b.Top + Px(37), b.Width - Px(22), Px(22)), Muted, flags);
            if (Timeline.Focused) e.DrawFocusRectangle();
        }

        static string DraftKey(XElement n)
        {
            return (string)n.Attribute("id") + "|" + (string)n.Attribute("utc") + "|" +
                n.Element("text").Value.Length + ":" + n.Element("text").Value + "|" +
                n.Element("link").Value + "|" + (n.Element("file") == null ? "" :
                    (string)n.Element("file").Attribute("sha256") + (string)n.Element("file").Attribute("name"));
        }

        internal void Reload(XElement focus)
        {
            loading = true;
            Timeline.BeginUpdate();
            try
            {
                if (focus != null) Query.Clear();
                Timeline.Items.Clear();
                variants.Clear();
                foreach (var group in book.Search("").GroupBy(n => (string)n.Attribute("id")))
                    variants[group.Key] = group.Count();
                int index = 0;
                foreach (var hit in book.Results(Query.Text))
                {
                    var n = hit.Note;
                    if (n == focus) index = Timeline.Items.Count;
                    string kind = variants[(string)n.Attribute("id")] > 1 ? "Version" :
                        BookTitle(n) != "" ? "Reading" : n.Element("link").Value != "" ? "Link" :
                        n.Element("file") != null ? "File" : "Note";
                    int more = n.Elements("more").Count();
                    Timeline.Items.Add(new Row { Note = n, Hit = hit, Title = hit.Quote ?? Notebook.Headline(n),
                        Info = Notebook.LocalTime(n).ToString("MMM d, yyyy", CultureInfo.InvariantCulture)
                        + "   ·   " + (hit.Label ?? kind) + (more == 0 ? "" : "   ·   +" + more) });
                }
                int count = Timeline.Items.Count;
                if (count > 0) Timeline.SelectedIndex = index;
                noteCount.Text = "TIMELINE     " + count;
                noMatches.Visible = count == 0;
                noMatches.Text = Query.TextLength > 0 ? "No matching notes." :
                    "Your first saved note will appear here.";
                noMatches.BringToFront();
            }
            finally { Timeline.EndUpdate(); loading = false; }
            DisplayNote();
        }

        void LineOf(string value, Font font, Color color)
        {
            Detail.SelectionStart = Detail.TextLength;
            Detail.SelectionFont = font;
            Detail.SelectionColor = color;
            Detail.AppendText(value + "\n");
        }

        void DisplayNote()
        {
            if (selected != null)
            {
                string key = DraftKey(selected);
                if (Extra.TextLength == 0) drafts.Remove(key);
                else drafts[key] = Extra.Text;
            }
            var row = Timeline.SelectedItem as Row;
            selected = row == null ? null : row.Note;
            bool ready = selected != null;
            Extra.Enabled = add.Enabled = ready;
            copyLink.Visible = ready && selected.Element("link").Value != "";
            export.Visible = ready && selected.Element("file") != null;
            connection = ready && BookTitle(selected) == "" ? book.Related(selected) : null;
            related.Visible = ready && (connection != null || BookTitle(selected) != "");
            related.Text = connection == null ? "Same book" : "Related";
            Extra.Clear();
            Detail.Clear();
            section.Text = ready ? "Original" : "Your notebook";
            if (!ready)
            {
                LineOf(Query.TextLength == 0 ? "Start with a thought" : "No matching notes", heading, Pine);
                LineOf(Query.TextLength == 0 ? "Save text, a web link or a file above. Search with Ctrl+F." :
                    "Try another word or clear the search field.", normal, Muted);
                return;
            }
            string pending;
            if (drafts.TryGetValue(DraftKey(selected), out pending)) Extra.Text = pending;
            LineOf(Notebook.LocalTime(selected).ToString("f"), small, Muted);
            int start = Detail.TextLength;
            var hit = row.Hit;
            string original = selected.Element("text").Value;
            if (original.Length > 0) LineOf(original, body, Ink);
            var link = selected.Element("link").Value;
            if (hit.Part == selected.Element("link") && link != original) start = Detail.TextLength;
            if (link.Length > 0 && link != original) LineOf(link, normal, Pine);
            if (hit.Part != null && hit.Part == selected.Element("file")) start = Detail.TextLength;
            if (selected.Element("file") != null)
                LineOf("File   " + (string)selected.Element("file").Attribute("name"), strong, Pine);
            foreach (var x in selected.Elements("more").OrderBy(Notebook.LocalTime))
            {
                LineOf("\nFollow-up   ·   " + Notebook.LocalTime(x).ToString("g"), small, Pine);
                if (hit.Part == x) start = Detail.TextLength;
                LineOf(x.Value, normal, Ink);
            }
            if (connection != null)
                LineOf("\nRelated · " + connection.Term + "\n" + connection.Quote, small, Pine);
            if (hit.Part != null)
            {
                section.Text = hit.Label;
                var needle = hit.Term.Replace("\r\n", "\n").Replace('\r', '\n');
                int at = Detail.Text.IndexOf(needle, Math.Min(start, Detail.Text.Length), StringComparison.OrdinalIgnoreCase);
                if (at >= 0)
                {
                    Detail.Select(at, needle.Length);
                    Detail.SelectionBackColor = Color.FromArgb(255, 233, 176);
                }
            }
            else Detail.Select(0, 0);
            Detail.ScrollToCaret();
        }

        void Say(string message) { status.Text = message; }

        internal void SetFile(string path)
        {
            attached = path;
            filename.Text = path == null ? "Up to 8 MiB" : Path.GetFileName(path);
            remove.Visible = path != null;
        }

        internal void SaveNote()
        {
            var n = book.Save(Draft.Text, Url.Text, attached);
            Draft.Clear();
            Url.Clear();
            SetFile(null);
            Reload(n);
            Say("Saved on this PC.");
            Draft.Focus();
        }

        internal void AppendNote()
        {
            var n = book.Append(selected, Extra.Text);
            Extra.Clear();
            Reload(n);
            Detail.Select(Detail.TextLength, 0);
            Detail.ScrollToCaret();
            Say("Follow-up saved. The original is unchanged.");
        }

        void Attach()
        {
            using (var dialog = new OpenFileDialog { Title = "Attach a local file", RestoreDirectory = true })
                if (dialog.ShowDialog(this) == DialogResult.OK) SetFile(dialog.FileName);
        }

        void Backup()
        {
            using (var d = new SaveFileDialog { Title = "Back up all saved notes and attachments",
                Filter = "Jianxiang Windows backup|*.jxw", FileName = "Jianxiang-" + DateTime.Now.ToString("yyyyMMdd-HHmmss"),
                RestoreDirectory = true, OverwritePrompt = false })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return;
                book.Backup(d.FileName);
                Say("Backup saved. Keep this unencrypted file private.");
            }
        }

        void Export()
        {
            using (var d = new SaveFileDialog { Title = "Save a copy under a new name",
                FileName = (string)selected.Element("file").Attribute("name"), RestoreDirectory = true,
                OverwritePrompt = false, AddExtension = false })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return;
                Notebook.Export(selected, d.FileName);
                Say("Attachment saved.");
            }
        }

        void Restore()
        {
            using (var d = new OpenFileDialog { Title = "Merge a Windows backup",
                Filter = "Jianxiang Windows backup|*.jxw|All files|*.*", RestoreDirectory = true })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return;
                if (MessageBox.Show(this, "Merge this backup? Existing notes stay. Different versions are kept.",
                    "Restore", MessageBoxButtons.OKCancel, MessageBoxIcon.Question) != DialogResult.OK) return;
                var changes = book.Restore(d.FileName);
                Query.Clear();
                Reload(null);
                Say(String.Format("Added {0} notes and {1} follow-ups. Kept {2} conflicting versions.",
                    changes.Notes, changes.FollowUps, changes.Conflicts));
            }
        }

        void Attempt(Action run)
        {
            try { run(); }
            catch (Exception e)
            {
                MessageBox.Show(this, e.Message, "Jianxiang", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys key)
        {
            if (key == (Keys.Control | Keys.F)) { Query.Focus(); Query.SelectAll(); return true; }
            if (key == (Keys.Control | Keys.N)) { Draft.Focus(); return true; }
            if (key == (Keys.Control | Keys.Enter))
            {
                if (Extra.Focused) Attempt(AppendNote);
                else if (Draft.Focused || Url.Focused) Attempt(SaveNote);
                return true;
            }
            if (key == Keys.Escape && Query.Focused) { Query.Clear(); return true; }
            return base.ProcessCmdKey(ref msg, key);
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (e.CloseReason == CloseReason.UserClosing &&
                (Draft.TextLength + Url.TextLength + Extra.TextLength > 0 || attached != null || drafts.Count > 0))
            {
                e.Cancel = MessageBox.Show(this, "Close and discard unsaved drafts?", "Jianxiang",
                    MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes;
            }
            base.OnFormClosing(e);
        }
    }
}
