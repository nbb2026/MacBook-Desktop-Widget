// Footprints: the places you have been, lit up on a world map. A one-cell card shows a small world map with
// a dot per city and the counts (countries, provinces / states, cities); clicking it opens the Footprints
// window: a full map you can pan and zoom, the counts, the cities grouped by country and region, and a
// search box to add a city (Apple Maps search). Right-click a city in the list to remove it.
// The list is kept on this Mac only, in ~/Library/Application Support/MacBook Desktop Widget/footprints.json:
//   [{"name": "Shanghai", "region": "Shanghai", "country": "China", "code": "CN", "lat": 31.23, "lon": 121.47}, …]

import SwiftUI
import AppKit
import MapKit

struct FootCity: Codable, Identifiable, Equatable, Hashable {
    var name: String
    var region: String       // province / state
    var country: String
    var code: String         // ISO country code, for the continent
    var lat: Double
    var lon: Double
    var local: String? = nil         // the name in the local language; shown for places in China
    var localRegion: String? = nil
    var id: String { "\(code)|\(region)|\(name)" }
    var display: String { code == "CN" ? (local ?? name) : name }
    var displayRegion: String { code == "CN" ? (localRegion ?? region) : region }
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}

@MainActor
final class FootStore: ObservableObject {
    static let shared = FootStore()
    @Published private(set) var cities: [FootCity] = []
    @Published var mini: NSImage?               // the card's small map, with the dots drawn in
    @Published var results: [FootCity] = []     // search results in the window
    @Published var searching = false
    @Published var searchError: String?
    @Published var query = ""                   // the window's search box
    @Published var focus: FootFocus?            // where the window's map should fly to next
    /// The window map's display mode: dots only, or each visited city's whole area filled in.
    @Published var showAreas = UserDefaults.standard.bool(forKey: "footShowAreas") {
        didSet { UserDefaults.standard.set(showAreas, forKey: "footShowAreas") }
    }
    var frames: [String: CGRect] = [:]

    static let lit = Color(red: 0.30, green: 0.55, blue: 1.0)
    static let litNS = NSColor(red: 0.30, green: 0.55, blue: 1.0, alpha: 1)
    static let dotNS = NSColor(red: 0.93, green: 0.18, blue: 0.16, alpha: 1)     // the red dots on the maps
    static let areaNS = NSColor(red: 0.16, green: 0.47, blue: 1.0, alpha: 1)     // filled city areas (Areas mode)
    static let areaSelNS = NSColor(red: 0.05, green: 0.27, blue: 0.80, alpha: 1) // the city tapped in the list

    func focusOn(_ c: CLLocationCoordinate2D, distance: CLLocationDistance, city: String? = nil) {
        focus = FootFocus(coordinate: c, distance: distance, city: city)
    }

    nonisolated static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBook Desktop Widget/footprints.json")
    }

    init() {
        if let data = try? Data(contentsOf: Self.file), let list = try? JSONDecoder().decode([FootCity].self, from: data) {
            cities = list
        }
        renderMini()
    }

    var countries: [String] { Array(Set(cities.map(\.country))).sorted() }
    var regionCount: Int { Set(cities.map { $0.code + "|" + $0.region }).count }
    var continents: [String] { Array(Set(cities.map { Self.continent($0.code) })).sorted() }

    /// Cities grouped by country, then by region, in the order they were added.
    var grouped: [(country: String, regions: [(region: String, cities: [FootCity])])] {
        var order: [String] = []
        var byCountry: [String: [FootCity]] = [:]
        for c in cities {
            if byCountry[c.country] == nil { order.append(c.country) }
            byCountry[c.country, default: []].append(c)
        }
        return order.map { country in
            var rOrder: [String] = []
            var byRegion: [String: [FootCity]] = [:]
            for c in byCountry[country] ?? [] {
                if byRegion[c.region] == nil { rOrder.append(c.region) }
                byRegion[c.region, default: []].append(c)
            }
            return (country, rOrder.map { ($0, byRegion[$0] ?? []) })
        }
    }

    func add(_ c: FootCity) {
        guard !cities.contains(where: { $0.id == c.id }) else { return }
        cities.append(c)
        save()
        if c.code == "CN", c.local == nil { addChineseName(c) }
    }

    /// Places in China are shown with their Chinese names: ask Apple Maps for the name in Chinese.
    private func addChineseName(_ c: FootCity) {
        CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.lat, longitude: c.lon),
                                            preferredLocale: Locale(identifier: "zh_CN")) { marks, _ in
            guard let p = marks?.first else { return }
            let name = p.locality ?? p.subAdministrativeArea
            let region = p.administrativeArea
            MainActor.assumeIsolated {
                guard let i = self.cities.firstIndex(where: { $0.id == c.id }) else { return }
                if let name { self.cities[i].local = name }
                if let region { self.cities[i].localRegion = region }
                self.save()
            }
        }
    }

    func remove(_ c: FootCity) {
        cities.removeAll { $0.id == c.id }
        save()
    }

    private func save() {
        let url = Self.file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(cities) { try? data.write(to: url, options: .atomic) }
        renderMini()
    }

    // MARK: Search (Apple Maps)

    func search(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { results = []; return }
        searching = true
        searchError = nil
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = q
        req.resultTypes = [.address, .pointOfInterest]
        MKLocalSearch(request: req).start { resp, err in
            MainActor.assumeIsolated {
                self.searching = false
                var seen = Set<String>()
                self.results = (resp?.mapItems ?? []).compactMap { Self.city(from: $0.placemark) }
                    .filter { seen.insert($0.id).inserted }
                if self.results.isEmpty { self.searchError = err == nil ? "No place found" : "Search failed (offline?)" }
            }
        }
    }

    nonisolated static func city(from p: MKPlacemark) -> FootCity? {
        let name = p.locality ?? p.subAdministrativeArea ?? p.administrativeArea ?? p.name
        guard let name, let country = p.country else { return nil }
        let loc = p.coordinate
        return FootCity(name: name, region: p.administrativeArea ?? name, country: country,
                        code: p.isoCountryCode ?? "", lat: loc.latitude, lon: loc.longitude)
    }

    // MARK: Card map

    /// Latitudes the small map shows: most of the inhabited world, without the polar regions.
    static let miniRect: MKMapRect = {
        let top = MKMapPoint(CLLocationCoordinate2D(latitude: 66, longitude: 0)).y
        let bottom = MKMapPoint(CLLocationCoordinate2D(latitude: -52, longitude: 0)).y
        return MKMapRect(x: 0, y: top, width: MKMapSize.world.width, height: bottom - top)
    }()
    static let miniSize = NSSize(width: 148, height: 74)

    /// The small map. A MapKit snapshot shows at most about 180° of longitude, so the world is stitched from
    /// three 120° snapshots, drawn at 2x for the Retina screen, with a glowing dot per city.
    private var areaCache: [FootArea]?                  // areas.json, read once for the card's map

    func renderMini() {
        let rect = Self.miniRect
        let out = NSSize(width: Self.miniSize.width * 2, height: Self.miniSize.height * 2)
        let parts = 3
        let partW = rect.width / Double(parts)
        let shotW: CGFloat = 400
        let shotH = shotW * CGFloat(rect.height / partW)     // same shape as the part, so MapKit keeps it exactly
        var images = [NSImage?](repeating: nil, count: parts)
        var left = parts + 1                                  // the snapshots, and the areas
        let points = cities.map(\.coordinate)
        var shapes: [[[CLLocationCoordinate2D]]] = []         // each visited city's area: polygons of rings
        var spots: [CLLocationCoordinate2D] = []              // places with no area outline: a small blue mark

        func finish() {
            let img = NSImage(size: out)
            img.lockFocus()
            for (i, part) in images.enumerated() {
                part?.draw(in: NSRect(x: out.width * CGFloat(i) / CGFloat(parts), y: 0,
                                      width: out.width / CGFloat(parts), height: out.height),
                           from: .zero, operation: .copy, fraction: 1)
            }
            NSColor.black.withAlphaComponent(0.25).setFill()
            NSRect(origin: .zero, size: out).fill(using: .sourceAtop)
            // Same Web-Mercator projection as the map, measured in the map rect; NSImage is bottom-left based.
            func project(_ c: CLLocationCoordinate2D) -> NSPoint {
                let m = MKMapPoint(c)
                var x = (m.x - rect.minX) / rect.width
                if x < 0 { x += 1 }
                return NSPoint(x: CGFloat(x) * out.width, y: out.height - CGFloat((m.y - rect.minY) / rect.height) * out.height)
            }
            let fill = Self.areaNS.withAlphaComponent(0.55), edge = NSColor(red: 0.45, green: 0.70, blue: 1, alpha: 0.9)
            for polys in shapes {
                let path = NSBezierPath()
                path.windingRule = .evenOdd
                for ring in polys where ring.count > 2 {
                    path.move(to: project(ring[0]))
                    for c in ring.dropFirst() { path.line(to: project(c)) }
                    path.close()
                }
                fill.setFill(); path.fill()
                edge.setStroke(); path.lineWidth = 1.4; path.stroke()      // keeps a small city visible
            }
            for c in spots {
                let p = project(c)
                fill.setFill()
                NSBezierPath(rect: NSRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)).fill()
            }
            img.unlockFocus()
            mini = img
        }

        let cached = areaCache
        Task.detached {
            let areas = cached ?? FootArea.load()
            var found: [Int] = [], none: [CLLocationCoordinate2D] = []
            for c in points {
                if let i = FootArea.find(c, in: areas) { if !found.contains(i) { found.append(i) } } else { none.append(c) }
            }
            let polys = found.flatMap { areas[$0].rings }, missing = none
            await MainActor.run {
                self.areaCache = areas
                shapes = polys; spots = missing
                left -= 1
                if left == 0 { finish() }
            }
        }

        for i in 0..<parts {
            let opts = MKMapSnapshotter.Options()
            opts.mapRect = MKMapRect(x: rect.minX + partW * Double(i), y: rect.minY, width: partW, height: rect.height)
            opts.size = NSSize(width: shotW, height: shotH)
            opts.preferredConfiguration = MKImageryMapConfiguration()   // no labels at this size
            MKMapSnapshotter(options: opts).start { snap, err in
                if snap == nil { Store.log("footprints: map snapshot failed: \(err?.localizedDescription ?? "?")") }
                let image = snap?.image
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        images[i] = image
                        left -= 1
                        if left == 0 { finish() }
                    }
                }
            }
        }
    }

    // MARK: Window

    private var window: NSWindow?

    func openWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Footprints"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 820, height: 520)
            w.contentView = NSHostingView(rootView: FootprintsView(store: self))
            w.setFrameAutosaveName("Footprints")
            if w.frame.origin == .zero { w.center() }
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Continents

    nonisolated static func continent(_ code: String) -> String {
        let c = code.uppercased()
        let asia: Set<String> = ["CN", "HK", "MO", "TW", "JP", "KR", "KP", "MN", "SG", "MY", "TH", "VN", "LA", "KH", "MM",
                                 "PH", "ID", "BN", "TL", "IN", "PK", "BD", "LK", "NP", "BT", "MV", "AF", "IR", "IQ", "SY",
                                 "JO", "LB", "IL", "PS", "SA", "AE", "QA", "BH", "KW", "OM", "YE", "TR", "GE", "AM", "AZ",
                                 "KZ", "UZ", "TM", "KG", "TJ"]
        let europe: Set<String> = ["GB", "IE", "FR", "DE", "NL", "BE", "LU", "CH", "AT", "IT", "ES", "PT", "DK", "NO", "SE",
                                   "FI", "IS", "PL", "CZ", "SK", "HU", "SI", "HR", "BA", "RS", "ME", "MK", "AL", "GR", "BG",
                                   "RO", "MD", "UA", "BY", "LT", "LV", "EE", "RU", "MT", "CY", "MC", "SM", "VA", "AD", "LI"]
        let north: Set<String> = ["US", "CA", "MX", "GT", "BZ", "SV", "HN", "NI", "CR", "PA", "CU", "JM", "HT", "DO", "BS",
                                  "BB", "TT", "PR", "GL"]
        let south: Set<String> = ["BR", "AR", "CL", "PE", "CO", "VE", "EC", "BO", "PY", "UY", "GY", "SR"]
        let oceania: Set<String> = ["AU", "NZ", "FJ", "PG", "WS", "TO", "VU", "SB", "NC", "PF"]
        if asia.contains(c) { return "Asia" }
        if europe.contains(c) { return "Europe" }
        if north.contains(c) { return "North America" }
        if south.contains(c) { return "South America" }
        if oceania.contains(c) { return "Oceania" }
        if c == "AQ" { return "Antarctica" }
        return c.isEmpty ? "Other" : "Africa"
    }
}

// MARK: - Card (one grid cell: 164×164, inset 8pt in a 180×180 window)

struct FootprintsWidgetView: View {
    @ObservedObject var store: FootStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "globe.asia.australia.fill").foregroundStyle(FootStore.lit)
                Text("Footprints").font(.system(size: 13, weight: .bold))
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(red: 0.06, green: 0.09, blue: 0.16))
                if let img = store.mini {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "map").foregroundStyle(.secondary)
                }
            }
            .frame(width: FootStore.miniSize.width, height: FootStore.miniSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                count(store.countries.count, "countries")
                count(store.regionCount, "regions")
                count(store.cities.count, "cities")
            }
        }
        .padding(.horizontal, 8).padding(.top, 11).padding(.bottom, 10)
        .frame(width: 164, height: 164, alignment: .topLeading)
        .background(CardBackground())
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contextMenu {
            Button("Open Footprints") { store.openWindow() }
            Button("Show the list in Finder") { NSWorkspace.shared.activateFileViewerSelecting([FootStore.file]) }
            Divider()
            Button("Hide this widget") { WidgetManager.shared.setVisible(.foot, false) }
            Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
        }
        .padding(8)
    }

    func count(_ n: Int, _ label: String) -> some View {
        VStack(spacing: 0) {
            Text("\(n)").font(.system(size: 17, weight: .bold, design: .rounded).monospacedDigit())
            Text(label).font(.system(size: 8.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Window

struct FootprintsView: View {
    @ObservedObject var store: FootStore

    @Environment(\.colorScheme) var scheme   // follows the system: white in Light Mode, navy in Dark Mode
    static let navy = Color(red: 0.09, green: 0.11, blue: 0.19)
    var panel: Color { scheme == .dark ? Self.navy : .white }
    var gold: Color { scheme == .dark ? Color(red: 1.0, green: 0.82, blue: 0.35) : Color(red: 0.86, green: 0.47, blue: 0.0) }

    var body: some View {
        HStack(spacing: 0) {
            FootMapView(store: store)

            sidebar.frame(width: 320).background(panel)
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            // "Lit up 2 countries · 20 provinces · 50 cities", as on the poster
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("Lit up").foregroundStyle(.secondary)
                big(store.countries.count); Text(store.countries.count == 1 ? "country" : "countries").foregroundStyle(.secondary)
                big(store.regionCount); Text("regions").foregroundStyle(.secondary)
                big(store.cities.count); Text("cities").foregroundStyle(.secondary)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.top, 28)

            if !store.continents.isEmpty {
                Text("\(store.continents.count) \(store.continents.count == 1 ? "continent" : "continents"): " + store.continents.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }

            Picker("", selection: $store.showAreas) {
                Text("Dots").tag(false)
                Text("Areas").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .help("Areas fills in the whole city or district of every place you have been")

            // Add a city
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Add a city…", text: $store.query)
                        .textFieldStyle(.plain)
                        .onSubmit { store.search(store.query) }
                    if store.searching { ProgressView().controlSize(.small) }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                if let err = store.searchError { Text(err).font(.system(size: 10)).foregroundStyle(.orange) }
                ForEach(store.results) { r in
                    Button {
                        store.add(r); store.results = []; store.query = ""
                        store.focusOn(r.coordinate, distance: 2_000_000)
                    } label: {
                        HStack {
                            Image(systemName: "plus.circle.fill").foregroundStyle(FootStore.lit)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(r.name).font(.system(size: 12, weight: .semibold))
                                Text("\(r.region), \(r.country)").font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().opacity(0.3)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(store.grouped, id: \.country) { g in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(g.regions.first?.cities.first?.code == "CN" ? "中国" : g.country).font(.system(size: 13, weight: .bold)).foregroundStyle(gold)
                            ForEach(g.regions, id: \.region) { r in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(r.cities.first?.displayRegion ?? r.region).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                                    FlowRow(items: r.cities) { c in
                                        Text(c.display)
                                            .font(.system(size: 11))
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(Capsule().fill(FootStore.lit.opacity(0.18)))
                                            .onTapGesture(count: 1) {
                                                store.focusOn(c.coordinate, distance: 800_000, city: c.id)
                                            }
                                            .contextMenu { Button("Remove \(c.display)") { store.remove(c) } }
                                    }
                                }
                            }
                        }
                    }
                    if store.cities.isEmpty {
                        Text("No places yet. Search for a city above to light it up.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 18).padding(.bottom, 16)
    }

    func big(_ n: Int) -> some View {
        Text("\(n)").font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(gold)
    }
}

/// Chips that wrap onto the next line.
struct FlowRow<Item: Identifiable, Content: View>: View {
    let items: [Item]
    let content: (Item) -> Content

    var body: some View {
        FlowLayout(spacing: 5) { ForEach(items) { content($0) } }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 280
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += line + spacing; line = 0 }
            x += s.width + spacing; line = max(line, s.height)
        }
        return CGSize(width: width, height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; line = max(line, s.height)
        }
    }
}

// MARK: - Window map (MapKit's own map view: it draws thousands of border lines smoothly)

struct FootFocus {
    let coordinate: CLLocationCoordinate2D
    let distance: CLLocationDistance
    var city: String? = nil                     // the city tapped in the list: its area is drawn stronger
    let token = UUID()
}

/// The filled areas from areas.json (built with boundaries.json): China's cities and every country.
struct FootArea {
    let city: Bool                              // a city of China; else a country
    let name: String
    let rings: [[[CLLocationCoordinate2D]]]     // polygons, each: outer ring, then holes
    let box: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)

    nonisolated static func load() -> [FootArea] {
        let file = FootBounds.file.deletingLastPathComponent().appendingPathComponent("areas.json")
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { a in
            guard let polys = a["p"] as? [[[Double]]] else { return nil }
            let rings = polys.map { poly in
                poly.map { flat in
                    stride(from: 0, to: flat.count - 1, by: 2).map {
                        CLLocationCoordinate2D(latitude: flat[$0 + 1], longitude: flat[$0])
                    }
                }
            }
            let outer = rings.flatMap { $0.first ?? [] }
            guard !outer.isEmpty else { return nil }
            return FootArea(city: (a["k"] as? String) == "city", name: a["n"] as? String ?? "", rings: rings,
                            box: (outer.map(\.latitude).min()!, outer.map(\.latitude).max()!,
                                  outer.map(\.longitude).min()!, outer.map(\.longitude).max()!))
        }
    }

    nonisolated func contains(_ c: CLLocationCoordinate2D) -> Bool {
        guard c.latitude >= box.minLat, c.latitude <= box.maxLat,
              c.longitude >= box.minLon, c.longitude <= box.maxLon else { return false }
        return rings.contains { poly in
            var inside = false                              // even-odd over the outer ring and its holes
            for ring in poly {
                var j = ring.count - 1
                for i in ring.indices {
                    let a = ring[i], b = ring[j]
                    if (a.latitude > c.latitude) != (b.latitude > c.latitude),
                       c.longitude < (b.longitude - a.longitude) * (c.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                        inside.toggle()
                    }
                    j = i
                }
            }
            return inside
        }
    }

    /// The city or district area a place lies in (none where no outline was downloaded).
    /// A place on the coast can fall just outside the simplified outline: then the nearest area within
    /// about 30 km.
    nonisolated static func find(_ c: CLLocationCoordinate2D, in areas: [FootArea]) -> Int? {
        if let i = areas.firstIndex(where: { $0.city && $0.contains(c) }) { return i }
        var best: (Int, Double)?
        for (i, a) in areas.enumerated() where a.city {
            guard c.latitude > a.box.minLat - 0.3, c.latitude < a.box.maxLat + 0.3,
                  c.longitude > a.box.minLon - 0.3, c.longitude < a.box.maxLon + 0.3 else { continue }
            for p in a.rings.joined().joined() {
                let d = hypot(p.latitude - c.latitude, (p.longitude - c.longitude) * cos(c.latitude * .pi / 180))
                if d < 0.3, d < best?.1 ?? .infinity { best = (i, d) }
            }
        }
        return best?.0
    }

    func polygon() -> MKMultiPolygon {
        MKMultiPolygon(rings.compactMap { poly -> MKPolygon? in
            guard var outer = poly.first else { return nil }
            let holes = poly.dropFirst().map { r -> MKPolygon in var r = r; return MKPolygon(coordinates: &r, count: r.count) }
            return MKPolygon(coordinates: &outer, count: outer.count, interiorPolygons: holes)
        })
    }
}

/// Border lines from ~/Library/Application Support/MacBook Desktop Widget/boundaries.json, built by
/// tools/footprints_boundaries.py. Without the file the map shows Apple's own borders only.
enum FootBounds {
    nonisolated static var file: URL {
        FootStore.file.deletingLastPathComponent().appendingPathComponent("boundaries.json")
    }

    nonisolated static func load() -> [String: MKMultiPolyline] {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [[Double]]] else { return [:] }
        var out: [String: MKMultiPolyline] = [:]
        for (layer, lines) in obj {
            let polylines = lines.map { flat -> MKPolyline in
                var coords = stride(from: 0, to: flat.count - 1, by: 2).map {
                    CLLocationCoordinate2D(latitude: flat[$0 + 1], longitude: flat[$0])
                }
                return MKPolyline(coordinates: &coords, count: coords.count)
            }
            let multi = MKMultiPolyline(polylines)
            multi.title = layer
            out[layer] = multi
        }
        return out
    }
}

final class FootPin: NSObject, MKAnnotation {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let title: String?
    init(_ c: FootCity) { id = c.id; coordinate = c.coordinate; title = c.display }
}

/// A place name drawn with a thick halo in the background colour (white in Light Mode, black in Dark Mode),
/// so it stays readable over roads, borders and Apple's own labels.
final class FootLabel: NSView {
    var text = "" { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    static let font = NSFont.systemFont(ofSize: 12.5, weight: .bold)
    override var isFlipped: Bool { true }

    private var attrs: [NSAttributedString.Key: Any] { [.font: Self.font, .foregroundColor: NSColor.labelColor] }
    var size: NSSize {
        let s = (text as NSString).size(withAttributes: attrs)
        return NSSize(width: ceil(s.width) + 8, height: ceil(s.height) + 4)
    }

    override func draw(_ dirty: NSRect) {
        let origin = NSPoint(x: 4, y: 2)
        var halo = attrs
        halo[.strokeColor] = NSColor.textBackgroundColor.withAlphaComponent(0.95)
        halo[.strokeWidth] = 9.0                       // positive: stroke only, centred on the glyph outline
        (text as NSString).draw(at: origin, withAttributes: halo)
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }
}

/// A red dot with the place name under it. Names hide when zoomed far out, where they would pile up.
final class FootDotView: MKAnnotationView {
    let label = FootLabel()

    static let dot: NSImage = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
        FootStore.dotNS.withAlphaComponent(0.28).setFill()
        NSBezierPath(ovalIn: r).fill()
        let inner = NSBezierPath(ovalIn: r.insetBy(dx: 4.5, dy: 4.5))
        FootStore.dotNS.setFill(); inner.fill()
        NSColor.white.setStroke(); inner.lineWidth = 1.2; inner.stroke()
        return true
    }

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        image = Self.dot
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ name: String, labelled: Bool) {
        label.text = name
        label.isHidden = !labelled
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let s = label.size
        let y = isFlipped ? bounds.maxY - 2 : bounds.minY - s.height + 2
        label.frame = NSRect(x: bounds.midX - s.width / 2, y: y, width: s.width, height: s.height)
    }
}

struct FootMapView: NSViewRepresentable {
    @ObservedObject var store: FootStore

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        config.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = config
        map.showsZoomControls = true
        map.showsCompass = true
        context.coordinator.map = map
        let coordinator = context.coordinator
        Task.detached {
            let bounds = FootBounds.load()
            await MainActor.run { coordinator.setBounds(bounds) }
            let areas = FootArea.load()
            await MainActor.run { coordinator.setAreas(areas) }
        }
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.sync(store.cities, focus: store.focus)
        context.coordinator.updateAreas(store.cities, on: store.showAreas)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var map: MKMapView?
        private var bounds: [String: MKMultiPolyline] = [:]
        private var shown: Set<String> = []
        private var pins: [String: FootPin] = [:]
        private var fitted = false
        private var lastFocus: UUID?
        private var areas: [FootArea] = []
        private var areaOf: [String: Int] = [:]           // city id → index in areas (nil: none found)
        private var areaOverlays: [MKOverlay] = []
        private var areaKey = ""
        private var cities: [FootCity] = []
        private var areasOn = false
        private var selected: String?                     // the city tapped in the list

        func setAreas(_ a: [FootArea]) {
            areas = a; areaOf = [:]; areaKey = ""
            updateAreas(cities, on: areasOn)
        }

        /// Areas mode: fill each visited city's area (once per area, however many places are in it),
        /// with the city last tapped in the list stronger.
        func updateAreas(_ cities: [FootCity], on: Bool) {
            self.cities = cities; areasOn = on
            guard let map else { return }
            var idx: [Int] = []
            if on {
                for c in cities {
                    if areaOf[c.id] == nil, let i = FootArea.find(c.coordinate, in: areas) { areaOf[c.id] = i }
                    if let i = areaOf[c.id], !idx.contains(i) { idx.append(i) }
                }
            }
            let sel = selected.flatMap { areaOf[$0] }
            let key = idx.map(String.init).joined(separator: ",") + "|" + (sel.map(String.init) ?? "")
            guard key != areaKey else { return }
            areaKey = key
            map.removeOverlays(areaOverlays)
            areaOverlays = idx.map { i in
                let m = areas[i].polygon()
                m.title = i == sel ? "selected" : "area"
                return m
            }
            map.addOverlays(areaOverlays, level: .aboveRoads)
        }

        func setBounds(_ b: [String: MKMultiPolyline]) {
            bounds = b
            updateLines()
        }

        /// Which border layers to draw at the current zoom (by the map's height in degrees of latitude).
        /// Zoomed in closer than `appleDrawsBelow`, Apple Maps draws its own, more exact borders, so ours go
        /// away rather than lie on top of them. City borders also wait until about one province fills the map.
        static let appleDrawsBelow = 9.0
        func wanted(_ span: Double) -> Set<String> {
            guard span >= Self.appleDrawsBelow else { return [] }
            return span < 16 ? ["country", "province", "city"] : ["country", "province"]
        }

        func updateLines() {
            guard let map else { return }
            let want = wanted(map.region.span.latitudeDelta).filter { bounds[$0] != nil }
            for layer in shown.subtracting(want) { if let m = bounds[layer] { map.removeOverlay(m) } }
            for layer in ["country", "province", "city"] where want.contains(layer) && !shown.contains(layer) {
                if let m = bounds[layer] { map.addOverlay(m, level: .aboveLabels) }
            }
            shown = want
        }

        func sync(_ cities: [FootCity], focus: FootFocus?) {
            guard let map else { return }
            let wanted = Dictionary(uniqueKeysWithValues: cities.map { ($0.id, $0) })
            for (id, pin) in pins where wanted[id] == nil || wanted[id]?.display != pin.title {
                map.removeAnnotation(pin); pins[id] = nil
            }
            for (id, c) in wanted where pins[id] == nil {
                let pin = FootPin(c); pins[id] = pin; map.addAnnotation(pin)
            }
            if !fitted, !pins.isEmpty {
                fitted = true
                map.showAnnotations(Array(pins.values), animated: false)
            }
            if let focus, focus.token != lastFocus {
                lastFocus = focus.token
                selected = focus.city
                areaKey = ""
                map.setCamera(MKMapCamera(lookingAtCenter: focus.coordinate, fromDistance: focus.distance, pitch: 0, heading: 0),
                              animated: true)
            }
        }

        /// Names only once zoomed in to a few provinces; further out the dots alone.
        func labelled(_ map: MKMapView) -> Bool { map.region.span.latitudeDelta < 14 }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            updateLines()
            let on = labelled(mapView)
            for a in mapView.annotations {
                if let v = mapView.view(for: a) as? FootDotView, v.label.isHidden == on { v.label.isHidden = !on }
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? FootPin else { return nil }
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: "dot") as? FootDotView)
                ?? FootDotView(annotation: pin, reuseIdentifier: "dot")
            view.annotation = pin
            view.show(pin.title ?? "", labelled: labelled(mapView))
            return view
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let area = overlay as? MKMultiPolygon {
                let r = MKMultiPolygonRenderer(multiPolygon: area)
                let strong = area.title == "selected"
                r.fillColor = (strong ? FootStore.areaSelNS : FootStore.areaNS).withAlphaComponent(strong ? 0.42 : 0.28)
                r.strokeColor = (strong ? FootStore.areaSelNS : FootStore.areaNS).withAlphaComponent(0.9)
                r.lineWidth = strong ? 1.6 : 0.8
                return r
            }
            guard let multi = overlay as? MKMultiPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let r = MKMultiPolylineRenderer(multiPolyline: multi)
            switch multi.title {
            case "country": r.strokeColor = NSColor.systemGray.withAlphaComponent(0.95); r.lineWidth = 1.4
            case "province": r.strokeColor = NSColor.systemGray.withAlphaComponent(0.75); r.lineWidth = 0.9
            default: r.strokeColor = NSColor.systemGray.withAlphaComponent(0.5); r.lineWidth = 0.6; r.lineDashPattern = [3, 2]
            }
            return r
        }
    }
}
