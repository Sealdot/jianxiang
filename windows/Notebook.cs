using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;

namespace Jianxiang
{
    // Notes and follow-ups are append-only. A restore never chooses a winner by date.
    internal sealed class Notebook : IDisposable
    {
        const int FileLimit = 8 * 1024 * 1024;
        const int LibraryLimit = 64 * 1024 * 1024;
        readonly FileStream writerLock;
        readonly string path;
        XElement data;
        string revision;

        public Notebook(string directory)
        {
            Directory.CreateDirectory(directory);
            path = Path.Combine(directory, "notes.jxw");
            writerLock = File.Open(path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            try
            {
                if (File.Exists(path)) data = Read(path, out revision);
                else if (File.Exists(path + ".previous"))
                    throw new InvalidDataException("Missing library. Check the previous copy before continuing.");
                else data = new XElement("jianxiang", new XAttribute("format", "windows-1"));
            }
            catch { writerLock.Dispose(); throw; }
        }

        public void Dispose() { writerLock.Dispose(); }

        static string Digest(byte[] bytes)
        {
            using (var hash = SHA256.Create())
                return Convert.ToBase64String(hash.ComputeHash(bytes));
        }

        static void Require(bool ok, string message)
        {
            if (!ok) throw new InvalidDataException(message);
        }

        static void Header(XElement part)
        {
            Guid id;
            DateTimeOffset time;
            Require(part.Attributes().Count() == 2 &&
                Guid.TryParseExact((string)part.Attribute("id"), "N", out id) &&
                DateTimeOffset.TryParseExact((string)part.Attribute("utc"), "o",
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out time) && time.Offset == TimeSpan.Zero,
                "Invalid record identifier or timestamp.");
        }

        static void CheckLink(string url)
        {
            Uri uri;
            Require(url != null && (url.Length == 0 || (url.Length <= 4096 &&
                Uri.TryCreate(url, UriKind.Absolute, out uri) &&
                (uri.Scheme == "https" || uri.Scheme == "http") &&
                uri.Host.Length > 0 && uri.UserInfo.Length == 0)),
                "Use a complete http:// or https:// link without credentials.");
        }

        static void CheckName(string name)
        {
            Require(!String.IsNullOrWhiteSpace(name) && name.Length <= 255 &&
                name.IndexOfAny(Path.GetInvalidFileNameChars()) == -1 &&
                name != "." && name != ".." && name == Path.GetFileName(name),
                "Invalid attachment name.");
        }

        static void CheckNote(XElement note)
        {
            Header(note);
            var text = note.Element("text");
            var link = note.Element("link");
            var file = note.Element("file");
            Require(note.Name == "note" && text != null && link != null &&
                !text.HasAttributes && !link.HasAttributes &&
                note.Nodes().OfType<XText>().All(x => String.IsNullOrWhiteSpace(x.Value)) &&
                note.Elements().All(x => !x.HasElements && (x == text || x == link || x == file || x.Name == "more")),
                "Invalid note structure.");
            CheckLink(link.Value);
            Require(!String.IsNullOrWhiteSpace(text.Value) || link.Value.Length > 0 || file != null,
                "Write a note, add a link or attach a file first.");
            if (file != null)
            {
                CheckName((string)file.Attribute("name"));
                Require(file.Value.Length <= (FileLimit + 2) / 3 * 4, "Attachment exceeds 8 MiB.");
                var bytes = Convert.FromBase64String(file.Value);
                Require(file.Attributes().Count() == 2 && bytes.Length <= FileLimit &&
                    Digest(bytes) == (string)file.Attribute("sha256"), "Damaged attachment.");
            }
            foreach (var more in note.Elements("more"))
            {
                Header(more);
                Require(!String.IsNullOrWhiteSpace(more.Value), "Empty follow-up.");
            }
        }

        static string FileDigest(Stream file)
        {
            file.Position = 0;
            using (var sha = SHA256.Create()) return Convert.ToBase64String(sha.ComputeHash(file));
        }

        static XElement Read(string source, out string digest)
        {
            var settings = new XmlReaderSettings {
                DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null,
                MaxCharactersInDocument = LibraryLimit, IgnoreComments = true
            };
            using (var stream = File.OpenRead(source))
            {
                Require(stream.Length <= LibraryLimit, "Backup exceeds 64 MiB.");
                digest = FileDigest(stream);
                stream.Position = 0;
                using (var xml = XmlReader.Create(stream, settings))
                {
                    var root = XDocument.Load(xml, LoadOptions.PreserveWhitespace).Root;
                    Require(root != null && root.Name == "jianxiang" && root.Attributes().Count() == 1 &&
                        (string)root.Attribute("format") == "windows-1" &&
                        root.Nodes().OfType<XText>().All(x => String.IsNullOrWhiteSpace(x.Value)),
                        "Choose a Jianxiang Windows backup.");
                    foreach (var note in root.Elements()) CheckNote(note);
                    return root;
                }
            }
        }

        static string Write(string destination, XElement root, string previousDigest)
        {
            // Stage beside the target. Never truncate the user's only copy.
            var temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
            bool owned = false;
            try
            {
                string digest;
                using (var stream = File.Open(temp, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
                {
                    owned = true;
                    using (var xml = XmlWriter.Create(stream, new XmlWriterSettings {
                        Encoding = new UTF8Encoding(false, true), NewLineHandling = NewLineHandling.Entitize
                    })) root.Save(xml);
                    Require(stream.Length <= LibraryLimit, "Library exceeds 64 MiB. No changes saved.");
                    stream.Flush(true);
                    digest = FileDigest(stream);
                }
                if (previousDigest == null) File.Move(temp, destination);
                else
                {
                    // A second copy of this app is locked out. Also catch edits by other tools.
                    using (var original = File.Open(destination, FileMode.Open, FileAccess.Read,
                        FileShare.Read | FileShare.Delete))
                    {
                        Require(FileDigest(original) == previousDigest,
                            "The library changed outside Jianxiang. Back up this view and reopen the app.");
                        File.Replace(temp, destination, destination + ".previous");
                    }
                }
                owned = false;
                return digest;
            }
            finally { if (owned && File.Exists(temp)) File.Delete(temp); }
        }

        void Commit(XElement next)
        {
            revision = Write(path, next, revision);
            data = next;
        }

        public void Backup(string destination) { Write(Path.GetFullPath(destination), data, null); }

        static XElement Record(string kind)
        {
            return new XElement(kind, new XAttribute("id", Guid.NewGuid().ToString("N")),
                new XAttribute("utc", DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture)));
        }

        public XElement Save(string text, string link, string attachment)
        {
            var note = Record("note");
            link = link.Trim();
            Uri url;
            if (link.Length == 0 && !text.Any(Char.IsWhiteSpace) &&
                Uri.TryCreate(text, UriKind.Absolute, out url) && (url.Scheme == "http" || url.Scheme == "https")
                && url.UserInfo.Length == 0) link = text;
            note.Add(new XElement("text", text), new XElement("link", link));
            if (attachment != null)
            {
                string name = Path.GetFileName(attachment);
                CheckName(name);
                byte[] bytes;
                using (var input = File.OpenRead(attachment))
                {
                    Require(input.Length <= FileLimit, "Choose a file up to 8 MiB.");
                    int size = (int)input.Length;
                    using (var reader = new BinaryReader(input)) bytes = reader.ReadBytes(size);
                    Require(bytes.Length == size, "Could not read the whole file.");
                }
                note.Add(new XElement("file", new XAttribute("name", name),
                    new XAttribute("sha256", Digest(bytes)), Convert.ToBase64String(bytes)));
            }
            CheckNote(note);
            var next = new XElement(data);
            next.Add(note);
            Commit(next);
            return note;
        }

        public static void Export(XElement note, string destination)
        {
            var bytes = Convert.FromBase64String(note.Element("file").Value);
            using (var stream = File.Open(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                stream.Write(bytes, 0, bytes.Length);
        }

        public static string Headline(XElement n)
        {
            string title = n.Element("text").Value.Trim();
            if (title.Length == 0) title = n.Element("link").Value;
            if (title.Length == 0) title = (string)n.Element("file").Attribute("name");
            return title.Split('\r', '\n')[0];
        }

        public static DateTime LocalTime(XElement n)
        {
            return DateTimeOffset.ParseExact((string)n.Attribute("utc"), "o", CultureInfo.InvariantCulture).LocalDateTime;
        }

        internal sealed class Hit
        {
            internal XElement Note, Part;
            internal string Label, Quote, Term;
        }

        static IEnumerable<string> Phrases(string input)
        {
            yield return input;
            if (input.Length == 0) yield break;
            var quoted = Regex.Match(input, "[“「\"]([^”」\"]{2,})[”」\"]");
            if (quoted.Success) yield return quoted.Groups[1].Value;
            string subject = input.Trim('?', '？', '。', '!', '！', '“', '”', '"', '「', '」').Trim();
            subject = Regex.Replace(subject, @"^(?:(?:what|where) did i (?:write|save|say|read|note)(?: about)?|how (?:do i|can i|to) use|(?:find|show|tell|remind)(?: me)?(?: my)?(?: notes?)?(?: about| on| of)?)\s+", "",
                RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
            subject = Regex.Replace(subject, "^(请问|帮我找|关于|有关)|(如何使用|怎么使用|怎么用|是什么|在哪里|的笔记|的原文|的资料)$", "").Trim();
            if (subject.Length >= 2 && subject != input)
            {
                yield return subject;
                string noun = Regex.Replace(subject, @"^(?:a|an|the)\s+", "", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
                if (noun.Length >= 3 && noun != subject) yield return noun;
            }
        }

        static Hit Locate(XElement n, string[] terms)
        {
            if (terms[0].Length == 0) return new Hit { Note = n };
            foreach (var term in terms)
            {
                int more = 0;
                foreach (var part in n.Elements())
                {
                    bool file = part.Name == "file";
                    string value = file ? (string)part.Attribute("name") : part.Value;
                    if (part.Name == "more") more++;
                    int index = value.IndexOf(term, StringComparison.OrdinalIgnoreCase);
                    if (index < 0) continue;
                    int left = Math.Max(0, index - 12);
                    int right = Math.Min(value.Length, index + term.Length + 50);
                    if (left > 0 && Char.IsLowSurrogate(value[left])) left--;
                    if (right < value.Length && Char.IsLowSurrogate(value[right])) right++;
                    var snippet = value.Substring(left, right - left).Replace('\n', ' ').Replace('\r', ' ');
                    return new Hit { Note = n, Part = part, Term = value.Substring(index, term.Length),
                        Label = file ? "File name" : part.Name == "more" ? "Follow-up " + more :
                            part.Name == "link" ? "Link" : "Original",
                        Quote = (left == 0 ? "" : "…") + snippet + (right == value.Length ? "" : "…") };
                }
            }
            return null;
        }

        internal IEnumerable<Hit> Results(string term)
        {
            var words = Phrases(term.Trim()).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            return data.Elements("note").Select(n => Locate(n, words)).Where(hit => hit != null)
                .OrderByDescending(hit => LocalTime(hit.Note));
        }

        public IEnumerable<XElement> Search(string term)
        {
            return Results(term).Select(hit => hit.Note);
        }

        // A suggestion requires an explicit tag or a distinctive, verbatim phrase.
        // Never use generated display strings, links or attachment bytes as evidence.
        internal Hit Related(XElement original)
        {
            var text = original.Element("text").Value;
            var sample = text.Substring(0, Math.Min(text.Length, 2400));
            var terms = Regex.Matches(Regex.Replace(sample, @"https?://\S+", "", RegexOptions.IgnoreCase),
                @"#[\p{L}\p{N}_-]{2,40}|[“「][^”」\r\n]{3,48}[”」]|\b[A-Z][a-z]{3,}\s+[A-Z][a-z]{3,}\b")
                .Cast<Match>().Select(m => m.Value.Trim('“', '”', '「', '」')).Distinct()
                .OrderByDescending(t => t.StartsWith("#", StringComparison.Ordinal)).ThenByDescending(t => t.Length)
                .Take(12).ToArray();
            if (terms.Length == 0) return null;
            var when = LocalTime(original);
            var candidates = data.Elements("note").Where(n => Id(n) != Id(original)
                && (LocalTime(n) < when || (LocalTime(n) == when && XNode.DocumentOrderComparer.Compare(n, original) < 0))
                && !String.Equals(n.Element("text").Value.Trim(), text.Trim(), StringComparison.OrdinalIgnoreCase))
                .OrderByDescending(LocalTime).ToArray();
            foreach (var term in terms)
            {
                foreach (var other in candidates)
                {
                    var hit = Locate(other, new[] {term});
                    if (hit != null && (hit.Part.Name == "text" || hit.Part.Name == "more") &&
                        !Regex.IsMatch(hit.Part.Value, @"https?://\S*" + Regex.Escape(term), RegexOptions.IgnoreCase)) return hit;
                }
            }
            return null;
        }

        // The ID alone is insufficient after divergent restores. Use exact fields too.
        static bool SameOriginal(XElement a, XElement b)
        {
            var af = a.Element("file");
            var bf = b.Element("file");
            return (string)a.Attribute("utc") == (string)b.Attribute("utc") &&
                a.Element("text").Value == b.Element("text").Value &&
                a.Element("link").Value == b.Element("link").Value &&
                ((af == null && bf == null) || (af != null && bf != null &&
                (string)af.Attribute("name") == (string)bf.Attribute("name") &&
                (string)af.Attribute("sha256") == (string)bf.Attribute("sha256")));
        }

        static string Id(XElement n) { return (string)n.Attribute("id"); }

        public XElement Append(XElement original, string text)
        {
            Require(!String.IsNullOrWhiteSpace(text), "Write a follow-up first.");
            Require(original != null && original.Parent == data, "Select a saved note first.");
            var next = new XElement(data);
            var target = next.Elements().Single(n => Id(n) == Id(original) && SameOriginal(n, original));
            var more = Record("more");
            more.Value = text;
            target.Add(more);
            Commit(next);
            return target;
        }

        public sealed class Changes { public int Notes, FollowUps, Conflicts; }

        public Changes Restore(string source)
        {
            string digest;
            var incoming = Read(source, out digest);
            var next = new XElement(data);
            var changes = new Changes();
            var groups = next.Elements().GroupBy(Id).ToDictionary(g => g.Key, g => g.ToList());
            foreach (var n in incoming.Elements())
            {
                List<XElement> variants;
                if (!groups.TryGetValue(Id(n), out variants))
                    groups.Add(Id(n), variants = new List<XElement>());
                var local = variants.FirstOrDefault(v => SameOriginal(v, n));
                if (local == null)
                {
                    if (variants.Count > 0) changes.Conflicts++;
                    local = new XElement(n);
                    local.Elements("more").Remove();
                    variants.Add(local);
                    next.Add(local);
                    changes.Notes++;
                }
                foreach (var item in n.Elements("more"))
                {
                    var existing = local.Elements("more").Where(v => Id(v) == Id(item));
                    if (existing.Any(v => v.Value == item.Value &&
                        (string)v.Attribute("utc") == (string)item.Attribute("utc"))) continue;
                    if (existing.Any()) changes.Conflicts++;
                    local.Add(new XElement(item));
                    changes.FollowUps++;
                }
            }
            if (changes.Notes + changes.FollowUps > 0) Commit(next);
            return changes;
        }
    }
}
