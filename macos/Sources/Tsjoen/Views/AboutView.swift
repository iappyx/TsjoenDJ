import SwiftUI

/// Tsjoen DJ ▸ About Tsjoen DJ: icon, name, version, what it is, who made it, and the licenses.
struct AboutView: View {
    @State private var showsLicense = false
    @State private var showsThanks = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty || build == short ? "Version \(short)" : "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 112, height: 112).accessibilityHidden(true)
            Text("Tsjoen DJ").font(.system(size: 22, weight: .semibold))
            Text(version).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text("A free DJ app for your own music.").padding(.top, 6)
            Text("Local only · no accounts · no telemetry").font(.caption).foregroundStyle(.tertiary)
            HStack(spacing: 4) {
                Text("© 2026 iappyx")
                if let site = URL(string: "https://iappyx.github.io/") {
                    Text("·")
                    Link("iappyx.github.io", destination: site)
                }
            }
            .font(.callout).padding(.top, 10)
            Text("Released under the MIT License.").font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("License") { showsLicense = true }
                Button("Acknowledgements") { showsThanks = true }
            }
            .controlSize(.small).padding(.top, 10)
        }
        .padding(.vertical, 28).padding(.horizontal, 40)
        .frame(width: 420)
        .sheet(isPresented: $showsLicense) {
            LicenseSheet()
        }
        .sheet(isPresented: $showsThanks) { TextSheet(title: "Acknowledgements") { NoticeList(notices: ThirdParty.parse(Self.bundled("THIRD_PARTY_NOTICES", "md"))) } }
    }

    static func bundled(_ name: String, _ type: String) -> String {
        Bundle.main.url(forResource: name, withExtension: type).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "Copyright (c) 2026 iappyx. Released under the MIT License."
    }
}

struct LicenseSheet: View {
    var body: some View {
        TextSheet(title: "MIT License") {
            Text(LicenseText.reflow(AboutView.bundled("LICENSE", "txt"))).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TextSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            ScrollView { content }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 440)
    }
}

/// Software inside the app, from `THIRD_PARTY_NOTICES.md`.
struct ThirdParty: Identifiable {
    var id: String { name }
    let name: String
    var license = ""
    var source: URL?
    var text = ""

    static func parse(_ file: String) -> [ThirdParty] {
        var all: [ThirdParty] = []
        var quoted = false
        for line in file.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                quoted.toggle()
            } else if !quoted, line.hasPrefix("## ") {
                all.append(ThirdParty(name: String(line.dropFirst(3))))
            } else if let last = all.indices.last {
                let rest = { (key: String) in line.hasPrefix(key) ? line.dropFirst(key.count).trimmingCharacters(in: .whitespaces) : nil }
                if quoted {
                    all[last].text += line + "\n"
                } else if let license = rest("License:") {
                    all[last].license = license
                } else if let source = rest("Source:") {
                    all[last].source = URL(string: source)
                }
            }
        }
        return all
    }
}

private struct NoticeList: View {
    let notices: [ThirdParty]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("Tsjoen DJ is built with the work of these projects. Thank you to everyone who made them.").foregroundStyle(.secondary).padding(.bottom, 4)
            ForEach(notices) { n in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        if let source = n.source { Link(source.absoluteString, destination: source) }
                        if !n.text.isEmpty { Text(LicenseText.reflow(n.text)).textSelection(.enabled) }
                    }
                    .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                } label: {
                    HStack {
                        Text(n.name)
                        Spacer()
                        Text(n.license).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .font(.callout)
    }
}

/// License files are wrapped at about 80 columns; shown in a narrower window those breaks land
/// mid-sentence. Joins the lines of each paragraph so the text wraps to the window. Blank lines,
/// list items, copyright lines and lines after a short line (headings) keep their own line.
enum LicenseText {
    static func reflow(_ text: String) -> String {
        var paragraphs: [String] = []
        var current = ""
        var previous = ""
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !current.isEmpty { paragraphs.append(current) }
                current = ""
            } else if current.isEmpty {
                current = line
            } else if previous.count < 40 || startsOwnLine(line) {
                current += "\n" + line
            } else {
                current += " " + line
            }
            previous = line
        }
        if !current.isEmpty { paragraphs.append(current) }
        return paragraphs.joined(separator: "\n\n")
    }

    private static func startsOwnLine(_ line: String) -> Bool {
        line.range(of: #"^([-*•·]|\(?[0-9A-Za-z]{1,3}[.)])\s"#, options: .regularExpression) != nil
            || line.hasPrefix("Copyright") || line.hasPrefix("©")
    }
}
