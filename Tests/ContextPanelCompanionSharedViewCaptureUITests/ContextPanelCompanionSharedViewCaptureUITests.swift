import ContextPanelCompanionSupport
import ContextPanelCore
import ContextPanelValidationFixtures
import ContextPanelValidationGalleryUI
import ContextPanelWidgetUI
import SwiftUI
import UIKit
import WidgetKit
import XCTest

@MainActor
final class ContextPanelCompanionSharedViewCaptureUITests: XCTestCase {
    private static let maximumSampleCount = 6
    private static let sampleDelay: UInt32 = 3

    override func setUp() {
        continueAfterFailure = false
        // Text that formats dates reads the process's time zone and locale, not
        // SwiftUI's environment. Pin both so the image is the same on every host.
        setenv("TZ", "UTC", 1)
        tzset()
        NSTimeZone.default = TimeZone(identifier: "UTC") ?? .gmt
        UserDefaults.standard.setVolatileDomain(
            ["AppleLocale": "en_US_POSIX", "AppleLanguages": ["en-US"]],
            forName: UserDefaults.argumentDomain
        )
    }

    func testCaptureSharedView() throws {
        let request = try CaptureRequest(environment: ProcessInfo.processInfo.environment)
        #if !os(visionOS)
        // The image is drawn in this process. On visionOS, XCUITest's launch hangs at random
        // on hosted simulators, so the capture script checks the app starts with simctl instead.
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 90))
        #endif
        verifyRequest(request)

        try captureStableImages(named: "baseline", route: .captureBaseline)
        try captureStableImages(named: "routed", route: request.route)
    }

    private func verifyRequest(_ request: CaptureRequest) {
        XCTAssertEqual(
            request.fixtureTitle,
            ValidationFixtureCatalog.fixture(id: request.route.fixtureID).title
        )
        XCTAssertEqual(request.familyTitle, request.route.family.displayName)
        XCTAssertEqual(request.appearanceTitle, request.route.appearance.displayName)
        XCTAssertEqual(request.presentationTitle, request.route.presentation.displayName)
    }

    private func renderedGalleryPNG(route: ValidationGalleryRoute, sample: String) throws -> Data {
        let renderer = ImageRenderer(content: CaptureCellView(route: route, host: CaptureSurface.current.host))
        renderer.scale = SharedViewFrame.referenceScale
        renderer.isOpaque = false
        guard let image = renderer.uiImage else {
            throw CaptureError.pngEncodingFailed("\(sample): nothing drawn")
        }
        let result = SharedViewEncoding.encode(
            image,
            system: { $0.pngData() },
            pixels: { image in
                guard let cgImage = image.cgImage else { return nil }
                let width = cgImage.width, height = cgImage.height
                var bytes = [UInt8](repeating: 0, count: width * height * 4)
                let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                    guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                    return true
                }
                return drawn ? SharedViewEncoding.Pixels(width: width, height: height, premultipliedRGBA: bytes) : nil
            },
            describe: { image in
                guard let cgImage = image.cgImage else { return "an image without a CGImage, \(image.size) at \(image.scale)x" }
                return "\(cgImage.width)x\(cgImage.height), \(cgImage.bitsPerComponent)-bit, "
                    + "\(cgImage.colorSpace?.name.map { $0 as String } ?? "no color space"), alpha \(cgImage.alphaInfo.rawValue)"
            },
            recovered: { print("Wrote \(sample) directly: \($0)") }
        )
        switch result {
        case .success(let data):
            return data
        case .failure(let failure):
            throw CaptureError.pngEncodingFailed("\(sample): \(failure)")
        }
    }

    private func captureStableImages(
        named prefix: String,
        route: ValidationGalleryRoute
    ) throws {
        var previousData: Data?
        for sample in 1 ... Self.maximumSampleCount {
            let name = "\(prefix)-\(sample)"
            let data = try renderedGalleryPNG(route: route, sample: name)
            let attachment = XCTAttachment(
                data: data,
                uniformTypeIdentifier: "public.png"
            )
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            if data == previousData {
                return
            }
            previousData = data
            if sample < Self.maximumSampleCount {
                sleep(Self.sampleDelay)
            }
        }
    }
}

private enum CaptureSurface {
    case phone
    case tablet
    case spatial

    @MainActor
    static var current: Self {
        #if os(visionOS)
        .spatial
        #else
        switch UIDevice.current.userInterfaceIdiom {
        case .phone:
            .phone
        case .pad:
            .tablet
        default:
            preconditionFailure("Unsupported companion capture surface")
        }
        #endif
    }

    var host: SharedViewHost {
        switch self {
        case .phone:
            .phone
        case .tablet:
            .pad
        case .spatial:
            .vision
        }
    }
}

/// One shared-view cell in the frame its host gives it: a widget in its family
/// frame with the widget corner mask, or an app presentation filling its content
/// area. Nothing of the gallery screen around it is drawn.
private struct CaptureCellView: View {
    @Environment(\.colorScheme) private var hostColorScheme

    let route: ValidationGalleryRoute
    let host: SharedViewHost

    private let adapter = ValidationGalleryFixtureAdapter()

    private var presentationDate: Date {
        ValidationFixtureCatalog.referencePresentationDate
    }

    private var snapshot: WidgetSnapshot {
        adapter.snapshot(
            fixture: ValidationFixtureCatalog.fixture(id: route.fixtureID),
            presentationDate: presentationDate
        )
    }

    private var previewColorScheme: ColorScheme {
        switch route.appearance {
        case .adaptive:
            hostColorScheme
        case .light:
            .light
        case .dark:
            .dark
        }
    }

    private var themeVariant: CPWThemeVariant {
        previewColorScheme == .dark ? .dark : .light
    }

    private var frame: SharedViewFrame {
        route.presentation == .widget ? route.family.frame(on: host) : host.applicationFrame
    }

    var body: some View {
        ContextPanelWidgetContentView(
            family: route.presentation == .widget ? route.family.widgetFamily : .systemLarge,
            snapshot: snapshot,
            links: CompanionDeepLinks.previewLinks,
            showsResetCreditSurfaces: true,
            resetCreditMaximumAge: SnapshotFreshness.companionProviderMaximumAge,
            presentationDate: presentationDate
        )
        .cpwThemeVariant(themeVariant)
        .sharedViewFrame(frame) {
            CPWTheme.surface(variant: themeVariant)
        }
        .foregroundStyle(previewColorScheme == .dark ? Color.white : Color.black)
        .environment(\.colorScheme, previewColorScheme)
        .environment(\.locale, Locale(identifier: "en_US_POSIX"))
        .environment(\.timeZone, TimeZone(identifier: "UTC") ?? .gmt)
    }
}

private extension ValidationGalleryRoute {
    static let captureBaseline = ValidationGalleryRoute(
        fixtureID: .missing,
        family: .systemSmall,
        appearance: .adaptive,
        presentation: .widget
    )
}

private struct CaptureRequest {
    private static let urlEnvironmentKey = "CONTEXT_PANEL_SHARED_VIEW_URL"
    private static let expectedQueryNames = Set([
        "fixture",
        "family",
        "appearance",
        "presentation",
    ])

    let url: URL
    let route: ValidationGalleryRoute
    let fixtureTitle: String
    let familyTitle: String
    let appearanceTitle: String
    let presentation: String
    let presentationTitle: String

    init(environment: [String: String]) throws {
        let urlString = try Self.value(Self.urlEnvironmentKey, in: environment)
        guard let url = URL(string: urlString),
              let route = ValidationGalleryRoute(url: url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "contextpanelcompanion",
              components.host == "validation-gallery",
              components.path.isEmpty,
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.fragment == nil
        else {
            throw CaptureError.invalidRoute
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard Self.expectedQueryNames.contains(item.name),
                  query[item.name] == nil,
                  let value = item.value,
                  !value.isEmpty
            else {
                throw CaptureError.invalidRoute
            }
            query[item.name] = value
        }
        guard Set(query.keys) == Self.expectedQueryNames else {
            throw CaptureError.invalidRoute
        }

        let fixture = try Self.value("CONTEXT_PANEL_SHARED_VIEW_FIXTURE", in: environment)
        let family = try Self.value("CONTEXT_PANEL_SHARED_VIEW_FAMILY", in: environment)
        let appearance = try Self.value("CONTEXT_PANEL_SHARED_VIEW_APPEARANCE", in: environment)
        let presentation = try Self.value("CONTEXT_PANEL_SHARED_VIEW_PRESENTATION", in: environment)
        guard query["fixture"] == fixture,
              query["family"] == family,
              query["appearance"] == appearance,
              query["presentation"] == presentation
        else {
            throw CaptureError.routeMismatch
        }

        self.url = url
        self.route = route
        fixtureTitle = try Self.value(
            "CONTEXT_PANEL_SHARED_VIEW_FIXTURE_TITLE",
            in: environment
        )
        familyTitle = try Self.value(
            "CONTEXT_PANEL_SHARED_VIEW_FAMILY_TITLE",
            in: environment
        )
        appearanceTitle = try Self.value(
            "CONTEXT_PANEL_SHARED_VIEW_APPEARANCE_TITLE",
            in: environment
        )
        self.presentation = presentation
        presentationTitle = try Self.value(
            "CONTEXT_PANEL_SHARED_VIEW_PRESENTATION_TITLE",
            in: environment
        )
    }

    private static func value(
        _ key: String,
        in environment: [String: String]
    ) throws -> String {
        guard let value = environment[key],
              !value.isEmpty,
              value.utf8.count <= 256,
              !value.contains("\n"),
              !value.contains("\r")
        else {
            throw CaptureError.invalidEnvironment
        }
        return value
    }
}

private enum CaptureError: Error {
    case pngEncodingFailed(String)
    case invalidEnvironment
    case invalidRoute
    case routeMismatch
}
#if os(visionOS)
import ContextPanelSettingsUI

@MainActor
final class SpatialAccountOverviewCaptureTests: XCTestCase {
    func testCaptureSpatialOverview() throws {
        let now = ValidationFixtureCatalog.referencePresentationDate
        let dense = ValidationGalleryFixtureAdapter().snapshot(fixtureID: .denseAccounts, presentationDate: now)
        let denseOverview = dense.accountOverview(now: now)
        let ordinary = ImageRenderer(content: AccountDashboardPanel(overview: denseOverview, now: now,
            compact: true, openAccount: { _ in }, openDeadlines: {}).frame(width: 720))
        let enlarged = ImageRenderer(content: SpatialAccountOverviewPanel(overview: denseOverview, now: now,
            contentWidth: 720, openAccount: { _ in }, openDeadlines: {})
            .frame(width: 720).environment(\.dynamicTypeSize, .accessibility3))
        XCTAssertGreaterThan(try XCTUnwrap(enlarged.uiImage).size.height,
            try XCTUnwrap(ordinary.uiImage).size.height + 200,
            "Account text must grow, rather than only switching to the stacked layout.")
        let cases: [(String, ValidationFixtureID, CGFloat, ColorScheme, DynamicTypeSize)] = [
            ("wide-light", .denseAccounts, 1128, .light, .large),
            ("wide-dark", .denseAccounts, 1128, .dark, .large),
            ("medium-light", .denseAccounts, 810, .light, .large),
            ("narrow-light", .denseAccounts, 540, .light, .large),
            ("cards-boundary-light", .denseAccounts, 648, .light, .large),
            ("stale-dark", .stale, 810, .dark, .large),
            ("empty-light", .missing, 810, .light, .large),
            ("long-names-light", .fitFallback, 540, .light, .large),
            ("accessibility-dark", .denseAccounts, 768, .dark, .accessibility3),
            ("banked-accessibility-dark", .denseAccounts, 768, .dark, .accessibility5),
        ]
        for (name, fixtureID, width, scheme, textSize) in cases {
            let snapshot = ValidationGalleryFixtureAdapter().snapshot(
                fixture: ValidationFixtureCatalog.fixture(id: fixtureID), presentationDate: now)
            let stored = StoredUsageSnapshot(savedAt: now, snapshot: UsageSnapshot(generatedAt: snapshot.generatedAt, limits: snapshot.limits), reports: snapshot.reports)
            let document = snapshot.state == .setupNeeded ? nil : CompanionSyncDocument(storedSnapshot: stored, publishedAt: now)
            let presentation = CompanionSyncPresentation(result: CompanionSyncLoadResult(document: document, status: snapshot.status), now: now)
            var overview = snapshot.accountOverview(now: now, maximumAge: SnapshotFreshness.companionProviderMaximumAge)
            if name == "banked-accessibility-dark" {
                let credits = ProviderResetCreditSummary(availableCount: 3, observedAt: now,
                    coverage: .partial, knownExpiries: [now.addingTimeInterval(2 * 86_400), now.addingTimeInterval(5 * 86_400)])
                let report = StoredProviderReport(provider: .openAI, accountID: "sample-openai-a",
                    configuredAccountID: "sample-openai-a", accountName: "Sample OpenAI A", generatedAt: now,
                    resetCredits: credits, status: .healthy, errorMessage: nil)
                overview = AccountOverview(snapshot: stored.snapshot, reports: [report], now: now)
                XCTAssertEqual(overview.deadlines.map(\.expiresAt), credits.knownExpiries)
            }
            let content = VStack(alignment: .leading, spacing: 18) {
                Text("Sample data · Vision Pro shared view").font(.caption)
                // A synthetic sync shell; production reuses CompanionSyncStatusView from #807.
                VStack(alignment: .leading, spacing: 6) {
                    Label(presentation.title, systemImage: presentation.symbol).font(.headline)
                    if !presentation.detail.isEmpty {
                        Text(presentation.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let updatedAt = presentation.usageUpdatedAt {
                        Text("Usage updated " + SnapshotFreshness.compactAgeText(since: updatedAt, now: now))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                SpatialAccountOverviewPanel(overview: overview, now: now, contentWidth: width - 48,
                    openAccount: { _ in }, openDeadlines: {})
            }
            .padding(24).frame(width: width)
            .environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, textSize)
            .background(scheme == .dark ? Color.black : Color.white)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width)
            let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            attachment.name = "vision-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif
