import AppKit
import SwiftUI

private let wrInk = Color(red:0.06,green:0.26,blue:0.23)
private let wrPaper = Color(red:0.99,green:0.96,blue:0.84)
private let wrSun = Color(red:0.99,green:0.72,blue:0.35)
private let wrLink = URL(string:"https://weread.qq.com/r/weread-skills")!
private let wrAgreement = URL(string:"https://weread.qq.com/policy?type=api_agreement")!
private func wrDate(_ value: Int, time: Bool = false) -> String {
    guard value > 0 else { return "" }
    let f = DateFormatter()
    f.locale = Locale(identifier:"en_US")
    f.dateFormat = time ? "MMM d, HH:mm" : "MMM d, yyyy"
    return f.string(from:Date(timeIntervalSince1970:TimeInterval(value)))
}

// A small, resolution-independent frontispiece. The book is drawn in spreads.
private struct BookPlate: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.scaleBy(x:size.width/300,y:size.height/192)
            func line(_ a:CGPoint,_ b:CGPoint,_ color:Color,_ width:CGFloat = 1) {
                var p = Path()
                p.move(to:a); p.addLine(to:b)
                ctx.stroke(p,with:.color(color),lineWidth:width)
            }
            let sun = CGRect(x:115,y:18,width:70,height:70)
            for n in 0..<30 {
                let t = Double(n) * .pi / 15
                func point(_ r:CGFloat) -> CGPoint { CGPoint(x:150+r*cos(t),y:53+r*sin(t)) }
                line(point(43),point(n % 2 == 0 ? 51 : 47),wrSun.opacity(0.7))
            }
            ctx.fill(Path(ellipseIn:sun),with:.color(wrSun))
            for side:CGFloat in [-1,1] {
                func pt(_ x:CGFloat, _ y:CGFloat) -> CGPoint { .init(x:150+side*x,y:y) }
                for i in 0...4 {
                    let h = CGFloat(i), w = 134-h*6
                    var p = Path()
                    p.move(to:pt(0,95-h*2))
                    p.addQuadCurve(to:pt(w,74-h*8),control:pt(46,73-h*12))
                    p.addLine(to:pt(w+5,165-h*8))
                    p.addQuadCurve(to:pt(0,182-h*3),control:pt(52,150-h*10))
                    p.closeSubpath()
                    ctx.fill(p,with:.color(i == 0 ? wrSun : i == 4 ? wrPaper : .white))
                    ctx.stroke(p,with:.color(wrInk),lineWidth:1.5)
                }
                for n in 0..<5 {
                    let y = 90+CGFloat(n)*10
                    var p = Path()
                    p.move(to:pt(15,y))
                    p.addQuadCurve(to:pt(n == 4 ? 62 : 94,y-25),control:pt(44,y-24))
                    ctx.stroke(p,with:.color(n == 2 && side > 0 ? wrSun : wrInk.opacity(0.33)),lineWidth:n == 2 && side > 0 ? 5 : 1.2)
                }
            }
            var ribbon = Path()
            ribbon.addLines([CGPoint(x:76,y:48),CGPoint(x:88,y:49),CGPoint(x:88,y:89),CGPoint(x:82,y:82),CGPoint(x:76,y:89)])
            ribbon.closeSubpath()
            ctx.fill(ribbon,with:.color(Color(red:0.79,green:0.32,blue:0.21)))
        }.aspectRatio(300/192,contentMode:.fit).accessibilityHidden(true)
    }
}

struct WRPanel: View {
    @ObservedObject var reader: WRReader
    @State private var token = ""
    @State private var automatic = true
    @State private var confirm: Prompt?
    @State private var noteType = 0
    @FocusState private var searchFocused: Bool
    private enum Prompt: String, Identifiable {
        case bulk, forget, clear
        var id: String { rawValue }
    }
    private var l: WRLibrary { reader.library }
    private var stats: WRStats { reader.stats }
    private var busy: Bool { reader.running }
    private var canConnect: Bool { reader.available && !busy && !token.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    var body: some View {
        Group {
            if !reader.hasLibrary { welcome }
            else if reader.configuring { preferences }
            else { collection }
        }
        .tint(ReaderTheme.tint)
        .onReceive(NotificationCenter.default.publisher(for: .wrFind)) { _ in
            if reader.hasLibrary && !reader.configuring { searchFocused = true }
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .frame(minWidth:796,minHeight:556)
        .onChange(of:reader.running) { _,active in
            if !active && reader.filter == 4 { reader.filter = 2 }
        }
        .onChange(of:reader.selected) { _,_ in noteType = 0 }
        .onChange(of:reader.query) { _,_ in noteType = 0 }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.title == "WeRead · Jianxiang" { token = "" }
        }
        .alert(item:$confirm) { choice in
            switch choice {
            case .bulk:
                return Alert(title:Text("Do you have bulk access from Tencent?"),
                    message:Text("A standard key syncs one book at a time. Only enable bulk sync if Tencent has granted you separate permission. Sync starts immediately."),
                    primaryButton:.default(Text("I have permission, sync now")) { reader.bulk(true) },
                    secondaryButton:.cancel(Text("Keep per-book sync")))
            case .forget:
                return Alert(title:Text("Disconnect WeRead?"),message:Text("This removes the key from Keychain and stops updates. Your books and notes remain searchable."),
                    primaryButton:.destructive(Text("Disconnect")) { reader.disconnect(remove:false); token = "" },secondaryButton:.cancel(Text("Cancel")))
            case .clear:
                return Alert(title:Text("Remove WeRead data from this Mac?"),
                    message:Text("This disconnects WeRead and permanently removes local books, highlights, thoughts and notes imported from files. WeRead and your other Jianxiang notes are unaffected."),
                    primaryButton:.destructive(Text("Remove local data")) { reader.disconnect(remove:true); token = "" },secondaryButton:.cancel(Text("Cancel")))
            }
        }
    }
    private var welcome: some View {
        GeometryReader { bounds in
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:0) {
                    Label("Jianxiang   /   Reading",systemImage:"books.vertical").font(.system(size:13,weight:.medium)).foregroundStyle(wrPaper.opacity(0.86))
                    Spacer()
                    Text("Your books,\nyour thoughts.").font(.system(size:33,weight:.semibold,design:.serif)).lineSpacing(5)
                    Spacer()
                    BookPlate().frame(maxWidth:285).frame(maxWidth:.infinity)
                    Spacer()
                    Divider().overlay(wrPaper.opacity(0.32)).padding(.bottom,16)
                    Label("Only on this Mac",systemImage:"lock").font(.system(size:13,weight:.medium))
                    Text("Search your reading here. It stays off paired devices and cloud models.")
                        .font(.callout).lineSpacing(3).foregroundStyle(wrPaper.opacity(0.8)).padding(.top,7).fixedSize(horizontal:false,vertical:true)
                }
                .foregroundStyle(wrPaper).padding(34).frame(width:bounds.size.width * 0.40,height:bounds.size.height)
                .background(wrInk)
                VStack(alignment:.leading,spacing:0) {
                    Spacer()
                    Text("Connect WeRead").font(.system(size:26,weight:.semibold))
                    Text("Bring in your reading history and finished books. Choose which books to sync notes from, or import a file.")
                        .foregroundStyle(.secondary).lineSpacing(4).fixedSize(horizontal:false,vertical:true).padding(.top,12)
                    keyField.padding(.top,30)
                    Toggle("Sync hourly while Jianxiang is running",isOn:$automatic).padding(.top,17)
                    Button(action:connect) {
                        Text("Connect and sync").fontWeight(.medium).frame(maxWidth:.infinity)
                    }.controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canConnect).padding(.top,24)
                    feedback.padding(.top,12)
                    Spacer()
                    Divider().padding(.bottom,15)
                    HStack {
                        Button("Import notes…") { reader.chooseExport() }.buttonStyle(.borderless).tint(ReaderTheme.tint).disabled(busy || !reader.available)
                        Spacer()
                        Link("WeRead API terms",destination:wrAgreement).font(.callout)
                    }
                }.frame(maxWidth:424).padding(.horizontal,38).padding(.vertical,32)
                    .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.center)
            }
        }
    }
    private var keyField: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("WeRead API key").fontWeight(.medium)
                Spacer()
                Link(destination:wrLink) { Label("Get key",systemImage:"arrow.up.right.square") }
            }
            HStack(spacing:8) {
                SecureField(l.connected ? "Paste a new key" : "Paste your API key",text:$token)
                    .textContentType(.password).textFieldStyle(.plain).onSubmit { if canConnect { connect() } }
                    .accessibilityIdentifier("weread-key")
                Button("Paste") {
                    token = (NSPasteboard.general.string(forType:.string) ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                }.buttonStyle(.borderless).foregroundStyle(ReaderTheme.tint)
            }.padding(11).background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).stroke(.quaternary)).disabled(busy)
            Text("Copy the key from WeRead, then paste it here. Once verified, it’s stored in this Mac’s Keychain.")
                .font(.callout).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
        }
    }
    private func connect() {
        reader.sync(token:token,auto:reader.hasLibrary && l.connected ? l.automatic : automatic)
        token = ""
    }
    @ViewBuilder private var feedback: some View {
        if !reader.issue.isEmpty {
            Label {
                Text(reader.issue).foregroundStyle(.primary)
            } icon: {
                Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
            }.fixedSize(horizontal:false,vertical:true)
        } else if busy {
            HStack {
                ProgressView().controlSize(.small)
                Text(reader.progress).lineLimit(1)
                Spacer()
                Button("Stop") { reader.stop() }.buttonStyle(.borderless).tint(ReaderTheme.tint)
            }
        } else if !reader.progress.isEmpty {
            Text(reader.progress).foregroundStyle(.secondary).lineLimit(2)
        }
    }
    private var preferences: some View {
        VStack(spacing:0) {
            HStack {
                Button { reader.configuring = false; token = "" } label: { Label("Back to books",systemImage:"chevron.left") }
                    .buttonStyle(.borderless).keyboardShortcut(.cancelAction)
                Spacer()
                Text("Sync settings").font(.headline)
                Spacer()
                Text(l.connected ? "Connected" : "Disconnected").foregroundStyle(.secondary)
            }.padding(.horizontal,24).padding(.vertical,17)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    if l.connected {
                        Toggle("Sync hourly",isOn:Binding(get:{l.automatic},set:reader.automatic))
                            .toggleStyle(.switch).disabled(busy).font(.headline)
                        Text("Jianxiang checks for changes while it runs and catches up after sleep or a restart. Notes deleted in WeRead stay on this Mac.")
                            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        Divider()
                        Text("Highlights and thoughts").font(.headline)
                        Toggle("Sync notes for all books",isOn:Binding(get:{ l.bulk },set:{ if $0 { confirm = .bulk } else { reader.bulk(false) } }))
                            .disabled(busy)
                        Text("Choose Sync this book for individual books. Bulk sync needs separate permission from Tencent. Turning it off keeps individually selected books in sync.")
                            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        HStack {
                            Button("Recheck history") { reader.configuring = false; reader.sync(refresh:true) }.disabled(busy)
                            Button("Import notes…") { reader.chooseExport() }.disabled(busy)
                            Spacer()
                            Link("API terms",destination:wrAgreement)
                        }
                        Divider()
                    }
                    keyField
                    HStack {
                        if l.connected {
                            Button("Disconnect…",role:.destructive) { confirm = .forget }.disabled(busy)
                        } else { Toggle("Sync hourly",isOn:$automatic) }
                        Spacer()
                        Button(l.connected ? "Update key" : "Connect and sync",action:connect)
                            .buttonStyle(.borderedProminent).disabled(!canConnect).keyboardShortcut(.defaultAction)
                    }
                    feedback
                    Divider()
                    HStack {
                        Text("Reading data stays on this Mac.").foregroundStyle(.secondary).font(.callout)
                        Spacer()
                        Button("Remove local data…",role:.destructive) { confirm = .clear }.disabled(busy)
                    }
                }.frame(maxWidth:570,alignment:.leading).padding(28).frame(maxWidth:.infinity)
            }
        }
    }
    private var collection: some View {
        let books = l.ordered(reader.query).filter { book in
            switch reader.filter {
            case 1: return book.finished
            case 2: return book.remote > 0 || !book.notes.isEmpty
            case 3: return book.tracked || (l.bulk && book.remote > 0)
            case 4: return book.remote > 0 && book.notes.isEmpty && !book.tracked && !l.bulk
            default: return true
            }
        }
        let chosen = books.first { $0.id == reader.selected } ?? books.first
        return VStack(spacing:0) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:5) {
                    Text("WeRead").font(.title2.bold())
                    Text("Saved here · \(stats.books) books  ·  \(stats.finished) finished  ·  \(stats.lines + stats.thoughts) notes")
                        .monospacedDigit().foregroundStyle(.secondary).help("\(stats.lines) highlights and \(stats.thoughts) thoughts saved on this Mac")
                }
                Spacer()
                if busy {
                    Button("Stop") { reader.stop() }
                } else if l.connected {
                    Button(l.automatic ? "Pause hourly sync" : "Resume hourly sync") { reader.automatic(!l.automatic) }
                    Button { reader.sync() } label: { Label("Sync now",systemImage:"arrow.clockwise") }
                } else {
                    Button("Connect WeRead") { reader.configuring = true }.buttonStyle(.borderedProminent)
                }
                Button { reader.configuring = true } label: { Label("Settings",systemImage:"gearshape") }
            }.padding(.horizontal,22).padding(.vertical,16)
            Divider()
            HStack(spacing:0) {
                VStack(spacing:10) {
                    HStack {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search books, authors and notes",text:$reader.query).textFieldStyle(.plain)
                            .focused($searchFocused).accessibilityIdentifier("weread-search")
                        if !reader.query.isEmpty {
                            Button { reader.query = "" } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("Clear search")
                        }
                    }.padding(8).background(.quaternary,in:RoundedRectangle(cornerRadius:7)).padding(.top,14).padding(.horizontal,14)
                    if reader.filter == 4 {
                        HStack {
                            Text("Choose a book").font(.headline)
                            Spacer()
                            Button("Show all") { reader.filter = 0 }.buttonStyle(.borderless).tint(ReaderTheme.tint)
                        }.padding(.horizontal,17)
                    } else {
                        Picker("Filter books",selection:$reader.filter) {
                            Text("All").tag(0)
                            Text("Done").tag(1)
                            Text("Notes").tag(2)
                            Text("Tracked").tag(3)
                        }.pickerStyle(.segmented).labelsHidden().controlSize(.small).padding(.horizontal,14)
                    }
                    bookList(books,chosen?.id)
                    HStack {
                        Text("\(books.count) books").foregroundStyle(.secondary)
                        Spacer()
                        Button("Import notes…") { reader.chooseExport() }.buttonStyle(.borderless).tint(ReaderTheme.tint).disabled(busy)
                    }.padding(.horizontal,17).padding(.bottom,14)
                }.frame(width:292)
                Divider()
                if let b = chosen { detail(b).id(b.id) }
                else {
                    ContentUnavailableView(busy ? "Updating books" : reader.query.isEmpty && reader.filter == 0 ? "No reading history yet" : "No matching books",
                                           systemImage:"books.vertical",description:Text(busy ? "You can close this window. Sync will continue." : "Check sync status or change the filters."))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
            Divider()
            HStack(spacing:12) {
                if busy { feedback }
                else {
                    if !reader.issue.isEmpty {
                        feedback
                    } else {
                        Circle().fill(l.connected && l.automatic ? ReaderTheme.tint : .secondary).frame(width:7,height:7)
                        Text(!l.connected ? "On this Mac" : l.automatic ? "Hourly sync" : "Automatic sync paused")
                        if l.lastSync > 0 { Text("Last sync " + wrDate(l.lastSync,time:true)).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 4)
                    if stats.waiting > 0 && l.connected {
                        Button("Choose books (\(stats.waiting))") {
                            reader.query = ""
                            reader.filter = 4
                        }.buttonStyle(.borderless).tint(ReaderTheme.tint).fixedSize()
                            .help("These books have notes on WeRead. Choose one to download its notes.")
                    }
                    if stats.unknown > 0 { Text("\(stats.unknown) titles missing").foregroundStyle(.orange) }
                    if reader.issue.isEmpty && !reader.progress.isEmpty { Text(reader.progress).lineLimit(1).foregroundStyle(.secondary).help(reader.progress) }
                }
            }.font(.callout).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,11)
        }
    }
    private func bookList(_ books: [WRBook], _ selected: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:3) {
                    ForEach(books) { book in
                        let active = book.id == selected
                        let time = book.years.max().map { String($0) + " · " } ?? ""
                        let marker = book.notes.isEmpty ? (book.remote > 0 ? "Notes pending" : book.author) : "\(book.notes.count) saved"
                        Button {
                            reader.selected = book.id
                            noteType = 0
                        } label: {
                            VStack(alignment:.leading,spacing:6) {
                                HStack(spacing:5) {
                                    Text(book.display).font(.system(size:14,weight:active ? .semibold : .medium)).lineLimit(1)
                                    Spacer(minLength:0)
                                    if book.tracked || (l.bulk && book.remote > 0) {
                                        Image(systemName:"bookmark.fill").font(.caption).foregroundStyle(ReaderTheme.tint)
                                            .accessibilityLabel("Tracking")
                                    }
                                }
                                Text([time + book.state,marker].filter { !$0.isEmpty }.joined(separator:"  /  "))
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }.padding(.horizontal,12).padding(.vertical,11)
                                .background(active ? ReaderTheme.tint.opacity(0.13) : .clear,in:RoundedRectangle(cornerRadius:8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(book.id).accessibilityAddTraits(active ? [.isSelected] : [])
                            .onMoveCommand { direction in
                                guard let index = books.firstIndex(where:{ $0.id == selected }) else { return }
                                let next = index + (direction == .up ? -1 : direction == .down ? 1 : 0)
                                guard next != index, books.indices.contains(next) else { return }
                                reader.selected = books[next].id
                                proxy.scrollTo(books[next].id,anchor:.center)
                            }
                    }
                }.padding(.horizontal,12).padding(.vertical,4)
            }
            .onChange(of:selected,initial:true) { _,id in if let id { proxy.scrollTo(id) } }
        }
    }
    private func marked(_ text: String, term: String) -> Text {
        var value = AttributedString(text)
        if !term.isEmpty, let range = value.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
            value[range].backgroundColor = ReaderTheme.tint.opacity(0.22)
            value[range].foregroundColor = .primary
        }
        return Text(value)
    }
    private func detail(_ book: WRBook) -> some View {
        let term = reader.query.trimmingCharacters(in:.whitespacesAndNewlines)
        let matched = book.matchingNotes(term)
        let filterNotes = !term.isEmpty && !matched.isEmpty
        let rows = (filterNotes ? matched : book.matchingNotes("")).filter {
            noteType == 0 || $0.thought == (noteType == 2)
        }
        let followed = book.tracked || (l.bulk && book.remote > 0)
        return VStack(alignment:.leading,spacing:17) {
            HStack(alignment:.top,spacing:15) {
                VStack(alignment:.leading,spacing:7) {
                    Text(book.display).font(.system(size:23,weight:.semibold,design:.serif)).lineLimit(3).textSelection(.enabled)
                    if !book.author.isEmpty { Text(book.author).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled) }
                    Text([book.state,book.yearLabel].filter { !$0.isEmpty }.joined(separator:"  ·  ")).font(.callout).foregroundStyle(ReaderTheme.tint)
                }
                Spacer(minLength:0)
                if l.connected {
                    if followed {
                        Menu {
                            Button("Sync this book again") { reader.sync(only:book.id) }
                            if book.tracked && !l.bulk { Button("Stop tracking this book") { reader.untrack(book.id) } }
                        } label: { Label("Tracking",systemImage:"checkmark") }.fixedSize().disabled(busy)
                    } else {
                        Button("Sync this book") { reader.sync(only:book.id) }.buttonStyle(.borderedProminent).disabled(busy)
                    }
                }
            }
            if book.remote > 0 && book.notes.isEmpty && !followed {
                Text("On WeRead · \(book.lines) highlights and \(book.thoughts) thoughts").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Picker("Note type",selection:$noteType) {
                    Text("All").tag(0); Text("Highlights").tag(1); Text("Thoughts").tag(2)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Text("\(rows.count) " + (filterNotes ? "matches" : "saved")).foregroundStyle(.secondary)
            }
            Divider()
            if rows.isEmpty {
                VStack(spacing:12) {
                    Image(systemName:book.remote > 0 ? "text.book.closed" : "highlighter").font(.system(size:30,weight:.light)).foregroundStyle(ReaderTheme.tint)
                    Text(!book.notes.isEmpty ? "No matching notes in this category" : book.remote > 0 && !followed ? "Notes haven’t been imported" : "No text notes yet").font(.headline)
                    if book.notes.isEmpty {
                        Text(!l.connected ? "Connect WeRead or import a notes file." : followed ? "Updates will be checked on the next sync." : "Choose Sync this book to get this book’s highlights and thoughts.\nFuture syncs will check for changes.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:18) {
                        ForEach(rows) { n in
                            VStack(alignment:.leading,spacing:10) {
                                HStack {
                                    Label(n.thought ? "Thought" : "Highlight",systemImage:n.thought ? "bubble.left" : "highlighter")
                                        .foregroundStyle(n.thought ? ReaderTheme.tint : Color.secondary)
                                    marked(n.chapter, term: term).lineLimit(1).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(wrDate(n.created)).foregroundStyle(.secondary)
                                }.font(.callout)
                                if !n.quote.isEmpty {
                                    marked(n.quote, term: term).foregroundStyle(.secondary).lineSpacing(4).padding(.leading,12)
                                        .overlay(alignment:.leading) { Rectangle().fill(wrSun).frame(width:3) }
                                }
                                marked(n.content, term: term).font(.system(size:15)).lineSpacing(5)
                            }.textSelection(.enabled)
                            Divider()
                        }
                    }.padding(.trailing,8).padding(.bottom,24)
                }.id("\(book.id)-\(noteType)-\(term)")
            }
        }.padding(.horizontal,28).padding(.top,25).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(Color(nsColor:.textBackgroundColor))
    }
}
