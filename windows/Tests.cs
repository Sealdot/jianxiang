using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Windows.Forms;
using System.Xml.Linq;

namespace Jianxiang
{
    // This console probe loads the finished WinExe. No window is shown.
    internal static class Tests
    {
        const string Text = "  《The Living River》 Find the old ferry\r\n水面 <quiet> & still.  ";
        const string Link = "https://example.org/trails?q=gravel&day=2";
        const string First = "Come back at low tide.";
        static string root, folder, backup;
        static int checks;
        static readonly byte[] Bytes = { 0, 23, 42, 127, 128, 201, 255 };

        static void Expect(bool condition, string what)
        {
            if (!condition) throw new Exception("Failed: " + what);
            checks++;
        }

        static void Rejected(Action operation, string what)
        {
            try { operation(); }
            catch (IOException) { checks++; return; }
            catch (InvalidDataException) { checks++; return; }
            catch (System.Xml.XmlException) { checks++; return; }
            throw new Exception("Should reject: " + what);
        }

        static string FileIn(string name) { return Path.Combine(root, name); }

        static void Seed()
        {
            if (Directory.Exists(root)) throw new Exception("Use a new fixture folder.");
            Directory.CreateDirectory(root);
            var sample = FileIn("ferry-船.bin");
            File.WriteAllBytes(sample, Bytes);
            using (var b = new Notebook(folder))
            using (var ui = new NotebookWindow(b))
            {
                Expect(!ui.Visible && ui.Timeline.Items.Count == 0, "empty hidden window");
                Rejected(delegate { using (var other = new Notebook(folder)) {} }, "second writer");
                Rejected(delegate { b.Save("  ", "", null); }, "blank");
                Rejected(delegate { b.Save("x", "file:///anything", null); }, "unsafe link");
                var huge = FileIn("too-big.bin");
                using (var s = File.Create(huge)) s.SetLength(8 * 1024 * 1024 + 1);
                Rejected(delegate { b.Save("", "", huge); }, "oversized attachment");
                ui.Draft.Text = Text;
                ui.Url.Text = Link;
                ui.SetFile(sample);
                ui.SaveNote();
                Expect(ui.Timeline.Items.Count == 1 && ui.Draft.Text == "", "capture");
                ui.Extra.Text = First;
                ui.AppendNote();
                Expect(ui.Detail.Text.Contains(First), "show follow-up");
                Expect(b.Search("LOW TIDE").Single().Element("text").Value == Text, "exact original");
                ui.Draft.Text = "《The Living River》 See the far bank";
                ui.SaveNote();
                ui.Extra.Text = "pending";
                ui.Draft.Text = "unsaved draft";
                ui.Query.Text = "ferry-船";
                Expect(ui.Timeline.Items.Count == 1 && ui.Detail.Text.Contains("old ferry"), "file search");
                ui.Query.Text = "far bank";
                Expect(ui.Extra.Text == "pending" && ui.Draft.Text == "unsaved draft", "draft isolation");
                ui.Query.Text = "nothing matches this";
                Expect(ui.Timeline.Items.Count == 0, "filter");
                ui.Query.Clear();
                ui.Extra.Clear();
                ui.Draft.Text = "https://example.org/morning";
                ui.SaveNote();
                Expect(b.Search("morning").Single().Element("link").Value.EndsWith("/morning"), "URL capture");
                ui.Draft.Text = "";
                ui.Url.Text = "https://example.org/alone";
                ui.SaveNote();
                Expect(b.Search("alone").Count() == 1, "link only");
                ui.Query.Text = "gravel";
                Expect(ui.Timeline.Items.Count == 1 && ui.Detail.Text.Contains(First), "URL search");
                ui.Query.Clear();
                ui.Timeline.SelectedIndex = ui.Timeline.Items.Count - 1;
                foreach (Control part in ui.Controls) { var handle = part.Handle; }
                using (var image = new Bitmap(ui.Width, ui.Height))
                {
                    ui.DrawToBitmap(image, new Rectangle(Point.Empty, image.Size));
                    image.Save(FileIn("layout.png"), ImageFormat.Png);
                }
                Expect(!ui.Visible, "no foreground window");
                ui.Size = ui.MinimumSize;
                Expect(ui.Controls.Cast<Control>().All(c => ui.ClientRectangle.Contains(c.Bounds)), "minimum bounds");
                Expect(ui.Detail.Height > 40 && ui.Extra.Width > 200, "readable minimum size");
                Expect(ui.Detail.Text.Contains("ferry") && ui.Detail.Text.Contains(First), "original plus follow-up");
                b.Backup(backup);
                Rejected(delegate { b.Backup(backup); }, "overwrite backup");
                File.Delete(sample);
            }
        }

        static void Restart()
        {
            using (var b = new Notebook(folder))
            {
                Expect(b.Search("").Count() == 4, "restart");
                Expect(b.Search("《The Living River》").Count() == 2, "book");
                var n = b.Search("水面").Single();
                Expect(n.Element("text").Value == Text && n.Element("link").Value == Link, "original and link");
                var output = FileIn("recovered.bin");
                Notebook.Export(n, output);
                Expect(Bytes.SequenceEqual(File.ReadAllBytes(output)), "binary round trip");
                Rejected(delegate { Notebook.Export(n, output); }, "overwrite export");
                b.Append(n, "Local addition");
                var before = File.ReadAllBytes(Path.Combine(folder, "notes.jxw"));
                var repeat = b.Restore(backup);
                Expect(repeat.Notes + repeat.FollowUps == 0 && before.SequenceEqual(
                    File.ReadAllBytes(Path.Combine(folder, "notes.jxw"))), "idempotence");
                var branch = FileIn("branch.jxw");
                using (var other = new Notebook(FileIn("other")))
                {
                    var restored = other.Restore(backup);
                    Expect(restored.Notes == 4 && restored.FollowUps == 1, "restore to empty");
                    var fromBackup = other.Search("ferry").Single();
                    Expect(fromBackup.Element("text").Value == Text, "restored exact text");
                    Notebook.Export(fromBackup, FileIn("branch.bin"));
                    Expect(Bytes.SequenceEqual(File.ReadAllBytes(FileIn("branch.bin"))), "restored file");
                    other.Append(fromBackup, "Branch addition");
                    other.Save("Different new note", "", null);
                    other.Backup(branch);
                }
                var merged = b.Restore(branch);
                Expect(merged.Notes == 1 && merged.FollowUps == 1, "merge branches");
                var mine = b.Search("Local addition").Single();
                Expect(mine == b.Search("Branch addition").Single(), "both branches kept");
                var conflict = FileIn("conflict.jxw");
                var doc = XDocument.Load(backup, LoadOptions.PreserveWhitespace);
                var original = doc.Root.Elements("note").First();
                original.Element("text").Value = "Alternate ferry text";
                doc.Save(conflict);
                var fork = b.Restore(conflict);
                Expect(fork.Notes == 1 && fork.Conflicts == 1 && b.Search("Alternate").Count() == 1,
                    "conflicting original preserved");
                var forkAgain = b.Restore(conflict);
                Expect(forkAgain.Notes + forkAgain.FollowUps + forkAgain.Conflicts == 0, "variant dedup");
                original.Element("text").Value = Text;
                original.Element("more").Value = "Divergent follow-up";
                using (var writer = System.Xml.XmlWriter.Create(conflict, new System.Xml.XmlWriterSettings {
                    NewLineHandling = System.Xml.NewLineHandling.Entitize })) doc.Save(writer);
                var child = b.Restore(conflict);
                Expect(child.Notes == 0 && child.FollowUps == 1 && child.Conflicts == 1, "follow-up conflict");
                var repeated = b.Restore(conflict);
                Expect(repeated.Notes + repeated.FollowUps + repeated.Conflicts == 0, "conflict dedup");
                Expect(b.Search("Divergent").Single().Element("text").Value == Text, "unaltered text");

                var stable = File.ReadAllBytes(Path.Combine(folder, "notes.jxw"));
                var corrupt = FileIn("bad.jxw");
                original.Element("file").Value = "AAAA";
                doc.Save(corrupt);
                Rejected(delegate { b.Restore(corrupt); }, "damaged attachment");
                File.WriteAllText(corrupt, "<jianxiang>");
                Rejected(delegate { b.Restore(corrupt); }, "truncated data");
                File.WriteAllText(corrupt, "<!DOCTYPE a [<!ENTITY b 'x'>]><a>&b;</a>");
                Rejected(delegate { b.Restore(corrupt); }, "DTD");
                Expect(stable.SequenceEqual(File.ReadAllBytes(Path.Combine(folder, "notes.jxw"))), "atomic rejection");
                using (var second = new Notebook(FileIn("external")))
                {
                    second.Save("Before external edit", "", null);
                    var file = FileIn(Path.Combine("external", "notes.jxw"));
                    File.AppendAllText(file, " ");
                    var changed = File.ReadAllBytes(file);
                    Rejected(delegate { second.Save("stale", "", null); }, "external edit");
                    Expect(changed.SequenceEqual(File.ReadAllBytes(file)), "external data retained");
                    Expect(second.Search("stale").Count() == 0, "no false success");
                    Expect(!Directory.GetFiles(FileIn("external"), "*.tmp").Any(), "failed write cleanup");
                }
            }
        }

        static void Again()
        {
            using (var b = new Notebook(folder))
            using (var ui = new NotebookWindow(b))
            {
                Expect(b.Search("").Count() == 6, "post-merge restart");
                Expect(b.Search("ferry").Count() == 2, "both originals retained");
                var note = b.Search("gravel").Single(n => n.Element("text").Value == Text);
                Expect(note.Elements("more").Count() == 4, "all additions retained");
                Expect(note.Elements("more").Any(n => n.Value == First), "first addition retained");
                ui.Query.Text = "DIVERGENT";
                Expect(!ui.Visible && ui.Timeline.Items.Count == 1 && ui.Detail.Text.Contains("Local addition"),
                    "merged UI");
                Expect(File.Exists(Path.Combine(folder, "notes.jxw.previous")), "previous revision");
            }
        }

        static void Recall()
        {
            var destination = FileIn("recall");
            string text = new string('a', 12500) + "\r\n🌊 Amber Beacon marks the entrance. 琥珀航标往东走。";
            string name = FileIn("map-潮汐.txt");
            File.WriteAllText(name, "Attachment bytes stay out of search");
            string saved = FileIn("recall.jxw");
            using (var b = new Notebook(destination))
            {
                var old = b.Save(text, "https://example.org/estuary", name);
                var updated = b.Append(old, "First observation");
                b.Append(updated, "Watch the sunrise from the lighthouse.");
                var found = b.Results("琥珀航标如何使用？").Single();
                Expect(found.Label == "Original" && found.Quote.Contains("琥珀航标"), "Chinese question at end");
                Expect(b.Results("What did I write about the Amber Beacon?").Single().Term == "Amber Beacon", "English question");
                Expect(b.Results("Show me “Amber Beacon”").Single().Quote.Contains("entrance"), "verbatim excerpt");
                Expect(b.Results("lighthouse").Single().Label == "Follow-up 2", "which follow-up");
                Expect(b.Results("潮汐").Single().Label == "File name", "attachment name");
                Expect(!b.Search("Attachment bytes stay out").Any(), "no binary search");
                Expect(b.Results("estuary").Single().Label == "Link", "URL");
                Expect(!b.Search("observationWatch").Any(), "no cross-part quote");
                var later = b.Save("Photograph the Amber Beacon at dusk.", "", null);
                var related = b.Related(later);
                Expect(related != null && related.Term == "Amber Beacon" && related.Note.Element("text").Value == text, "related by quoted words");
                Expect(b.Related(b.Save("Plans for tomorrow", "", null)) == null, "no forced suggestion");
                b.Backup(saved);
            }
            using (var b = new Notebook(destination))
            using (var ui = new NotebookWindow(b))
            {
                ui.Draft.Text = "Draft stays here";
                ui.Query.Text = "琥珀航标如何使用？";
                Expect(ui.Timeline.Items.Count == 1 && ui.Timeline.Items[0].ToString().Contains("往东走"), "result quotes tail");
                Expect(ui.Detail.SelectedText == "琥珀航标" && ui.Detail.SelectionStart > 12000, "scroll to tail");
                ui.Query.Text = "lighthouse";
                Expect(ui.Detail.SelectedText == "lighthouse", "jump to follow-up");
                ui.Query.Text = "潮汐";
                Expect(ui.Detail.SelectedText == "潮汐", "jump to attachment");
                ui.Query.Text = "estuary";
                Expect(ui.Detail.SelectedText == "estuary", "jump to link");
                Expect(ui.Draft.Text == "Draft stays here" && !ui.Visible, "draft and background");
                Expect(b.Restore(saved).Notes == 0 && b.Search("琥珀航标").Single().Element("text").Value == text, "restore with exact original");
            }
        }

        [STAThread]
        static int Main(string[] args)
        {
            try
            {
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                root = Path.GetFullPath(args[1]);
                folder = FileIn("library");
                backup = FileIn("private.jxw");
                switch (args[0])
                {
                    case "seed": Seed(); break;
                    case "restart": Restart(); break;
                    case "again": Again(); break;
                    case "recall": Recall(); break;
                    default: throw new ArgumentException();
                }
                Console.WriteLine("PASS {0}: {1} checks", args[0], checks);
                return 0;
            }
            catch (Exception e) { Console.Error.WriteLine(e); return 1; }
        }
    }
}
