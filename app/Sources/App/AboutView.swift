import AppKit
import SwiftUI

/// 关于 Oru (prototype About.dc.html), in place of the standard panel.
struct AboutView: View {
    let showLicenses: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 104, height: 104)
            Text(verbatim: "Oru")
                .font(.system(size: 20, weight: .semibold))
                .padding(.top, 10)
            Text("Version \(Self.info("CFBundleShortVersionString")) (\(Self.info("CFBundleVersion")))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Text(verbatim: Self.info("NSHumanReadableCopyright"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 18)
            Button("Third-Party Licenses", action: showLicenses)
                .buttonStyle(.link)
                .font(.system(size: 12))
                .padding(.top, 12)
        }
        .padding(EdgeInsets(top: 8, leading: 24, bottom: 26, trailing: 24))
        .frame(width: 284)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// A key the build always writes into Info.plist (project.yml).
    private static func info(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else {
            fatalError("Info.plist has no \(key)")
        }
        return value
    }
}

/// 第三方软件许可: generated at build time by scripts/licenses.py from the
/// packages the engine ships, so it is never edited by hand.
struct LicensesView: View {
    struct Component: Decodable, Identifiable, Hashable {
        let name: String
        let version: String
        let license: String
        let text: String
        /// Where the source is offered, for licenses that require it (LGPL).
        let source: URL?
        var id: String { name }
    }

    private static let components: [Component] = {
        guard let url = Bundle.main.url(forResource: "ThirdPartyLicenses", withExtension: "json") else {
            fatalError("the build wrote no ThirdPartyLicenses.json")
        }
        do {
            return try JSONDecoder().decode([Component].self, from: Data(contentsOf: url))
        } catch {
            fatalError("ThirdPartyLicenses.json is unreadable: \(error)")
        }
    }()

    @State private var selection: Component.ID? = components.first?.id

    var body: some View {
        VStack(spacing: 0) {
            Table(Self.components, selection: $selection) {
                TableColumn("Name") { c in Text(verbatim: c.name) }
                TableColumn("Version") { c in Text(verbatim: c.version).foregroundStyle(.secondary) }
                    .width(80)
                TableColumn("License") { c in Text(verbatim: c.license).foregroundStyle(.secondary) }
            }
            .frame(height: 240)
            Divider()
            if let c = Self.components.first(where: { $0.id == selection }) {
                VStack(alignment: .leading, spacing: 8) {
                    if let source = c.source {
                        Link("Source Code", destination: source)
                            .font(.system(size: 12))
                    }
                    ScrollView {
                        Text(verbatim: c.text)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 560, height: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
