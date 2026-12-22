import CoreLocation
import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import TraceletSDK

final class StationaryExitFenceTests: XCTestCase {

    private let smartPeriodicConfig: [String: Any] = [
        "geo": [
            "desiredAccuracy": 0,
            "distanceFilter": 15.0,
            "stationaryRadius": 25.0,
            "periodicLocationInterval": 900,
            "periodicDesiredAccuracy": 2,
        ] as [String: Any],
        "motion": [
            "motionDetectionMode": 2,          // smart
            "stationaryTrackingMode": 0,       // periodic
            "stationaryPeriodicInterval": 120,
            "stationaryPeriodicAccuracy": 0,
            "speedMovingThreshold": 0.9,
            "speedWakeConfirmCount": 1,
            "isMoving": true,
        ] as [String: Any],
        "app": [
            "stopOnTerminate": false,
        ] as [String: Any],
    ]

    override func setUp() {
        super.setUp()
        StateManager().reset()
        TraceletSdk.shared.initialize()
        let stub = ExitFenceStubLocationManager()
        TraceletSdk.shared.locationEngine.locationManager = stub
        TraceletSdk.shared.locationEngine.regionMonitoringAvailable = { true }
        stub.delegate = TraceletSdk.shared.locationEngine
    }

    override func tearDown() {
        let sdk = TraceletSdk.shared
        if sdk.isReadyState {
            sdk.stop()
            sdk.reset(nil)
        } else {
            sdk.locationEngine?.stop()
        }
        StateManager().reset()
        super.tearDown()
    }

    // MARK: - Radius clamping

    func testStationaryExitRadiusClampsMinimumAndMaximum() {
        XCTAssertEqual(
            LocationEngine.stationaryExitRadius(configuredRadius: 25.0, maximumDistance: 10_000.0),
            150.0,
            "configured radii below CoreLocation's reliable exit threshold clamp up to 150 m")
        XCTAssertEqual(
            LocationEngine.stationaryExitRadius(configuredRadius: 250.0, maximumDistance: 10_000.0),
            250.0,
            "configured radii above 150 m are preserved")
        XCTAssertEqual(
            LocationEngine.stationaryExitRadius(configuredRadius: 50_000.0, maximumDistance: 10_000.0),
            10_000.0,
            "radii above maximumRegionMonitoringDistance are clamped down")
        XCTAssertEqual(
            LocationEngine.stationaryExitRadius(configuredRadius: .nan, maximumDistance: -1.0),
            150.0,
            "invalid inputs safely fall back to the 150 m minimum")
    }

    // MARK: - Arming, disarming, and stationary periodic config

    func testSwitchToStationaryPeriodicArmsExitFenceStartsVisitsAndUsesStationaryConfig() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: smartPeriodicConfig)
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        engine.start()
        XCTAssertNil(engine.armedStationaryExitRegion)

        engine.switchToStationaryPeriodic()

        XCTAssertEqual(engine.activePeriodicInterval, 120,
                       "stationary periodic must use stationaryPeriodicInterval (120s), not periodicLocationInterval (900s)")
        XCTAssertEqual(engine.activePeriodicDesiredAccuracy, 0,
                       "stationary periodic must use stationaryPeriodicAccuracy (0), not periodicDesiredAccuracy (2)")
        XCTAssertEqual(stub.startMonitoringCalls.count, 1)
        let armed = stub.startMonitoringCalls.first as? CLCircularRegion
        XCTAssertEqual(armed?.identifier, LocationEngine.stationaryExitRegionIdentifier)
        XCTAssertEqual(armed?.notifyOnEntry, false)
        XCTAssertEqual(armed?.notifyOnExit, true)
        XCTAssertEqual(armed?.radius ?? 0, 150.0, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(stub.startVisitsCount, 1)
        XCTAssertGreaterThanOrEqual(stub.startSlcCount, 1)

        engine.switchToContinuous()
        XCTAssertNil(engine.armedStationaryExitRegion)
        XCTAssertEqual(stub.stopMonitoringCalls.count, 1)
    }

    func testStandaloneStartPeriodicStillUsesPeriodicConfig() {
        let (engine, _, _) = makeIsolatedEngine(configOverrides: smartPeriodicConfig)

        engine.startPeriodic()
        XCTAssertEqual(engine.activePeriodicInterval, 900)
        XCTAssertEqual(engine.activePeriodicDesiredAccuracy, 2)
        engine.stopPeriodic()
    }

    func testArmStationaryExitFenceRespects20RegionCapAndReanchorThreshold() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: smartPeriodicConfig)
        let anchor = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        // When 20 user regions are already registered, never evict or exceed the cap.
        var fullRegions = Set<CLRegion>()
        for i in 0..<20 {
            fullRegions.insert(CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: 40.0 + Double(i) * 0.01, longitude: 10.0),
                radius: 100.0,
                identifier: "user_\(i)"))
        }
        stub.stubbedMonitoredRegions = fullRegions
        XCTAssertFalse(engine.armStationaryExitFence(at: anchor))
        XCTAssertTrue(stub.startMonitoringCalls.isEmpty)

        // With room available, arming once registers; re-arming 5 m away does not churn.
        stub.stubbedMonitoredRegions = []
        XCTAssertTrue(engine.armStationaryExitFence(at: anchor))
        XCTAssertEqual(stub.startMonitoringCalls.count, 1)

        let nearby = Self.sampleLocation(lat: 52.52004, lng: 13.4050, speed: 0.0)
        XCTAssertTrue(engine.armStationaryExitFence(at: nearby))
        XCTAssertEqual(stub.startMonitoringCalls.count, 1,
                       "minor GPS drift (< 25 m) must not churn CoreLocation region registrations")

        // Moving 100 m away re-anchors cleanly.
        let shifted = Self.sampleLocation(lat: 52.5210, lng: 13.4050, speed: 0.0)
        XCTAssertTrue(engine.armStationaryExitFence(at: shifted))
        XCTAssertEqual(stub.startMonitoringCalls.count, 2)
    }

    func testStopDisarmsStationaryExitFenceAndStopsVisits() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: smartPeriodicConfig)
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        engine.start()
        engine.switchToStationaryPeriodic()
        XCTAssertNotNil(engine.armedStationaryExitRegion)

        engine.stop()
        XCTAssertNil(engine.armedStationaryExitRegion)
        XCTAssertEqual(stub.stopMonitoringCalls.count, 1)
        XCTAssertEqual(stub.stopVisitsCount, 1)
    }

    // MARK: - CoreLocation wake callbacks

    func testDidStartMonitoringRequestsStateAndOutsideWakesParkedSmartSession() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        sdk.ready(config: smartPeriodicConfig)
        sdk.start()
        sdk.switchToStationaryPeriodicForce()
        XCTAssertFalse(sdk.stateManager.isMoving)
        XCTAssertFalse(sdk.locationEngine.isContinuousStreaming)

        let region = try! XCTUnwrap(sdk.locationEngine.armedStationaryExitRegion)
        sdk.locationEngine.locationManager(stub, didStartMonitoringFor: region)
        XCTAssertEqual(stub.requestStateCalls.map(\.identifier), [LocationEngine.stationaryExitRegionIdentifier])

        sdk.locationEngine.locationManager(stub, didDetermineState: .outside, for: region)

        XCTAssertTrue(sdk.stateManager.isMoving, "didDetermineState(.outside) must wake parked session")
        XCTAssertTrue(sdk.locationEngine.isContinuousStreaming)
        XCTAssertNil(sdk.locationEngine.armedStationaryExitRegion)
    }

    func testDidExitRegionWakesParkedSmartSessionToContinuous() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        sdk.ready(config: smartPeriodicConfig)
        sdk.start()
        sdk.switchToStationaryPeriodicForce()
        XCTAssertFalse(sdk.stateManager.isMoving)

        let region = try! XCTUnwrap(sdk.locationEngine.armedStationaryExitRegion)
        sdk.locationEngine.locationManager(stub, didExitRegion: region)

        XCTAssertTrue(sdk.stateManager.isMoving)
        XCTAssertTrue(sdk.locationEngine.isContinuousStreaming)
        XCTAssertNil(sdk.locationEngine.armedStationaryExitRegion)
    }

    func testVisitDepartureWakesParkedSessionWhileArrivalDoesNot() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        sdk.ready(config: smartPeriodicConfig)
        sdk.start()
        sdk.switchToStationaryPeriodicForce()

        let arrival = StubVisit(
            coordinate: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            departureDate: .distantFuture)
        sdk.locationEngine.locationManager(stub, didVisit: arrival)
        XCTAssertFalse(sdk.stateManager.isMoving, "CLVisit arrival must keep the session parked")

        let departure = StubVisit(
            coordinate: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            departureDate: Date())
        sdk.locationEngine.locationManager(stub, didVisit: departure)
        XCTAssertTrue(sdk.stateManager.isMoving, "CLVisit departure must wake the parked session")
        XCTAssertTrue(sdk.locationEngine.isContinuousStreaming)
    }

    func testStationaryExitWakesHeadlessAutoResumedSessionWithoutReady() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.5200, lng: 13.4050, speed: 0.0)

        // Persist an active parked session, then reset isReady to model a
        // killed-state relaunch where autoResumeTracking() runs without ready().
        _ = sdk.configManager.setConfig(smartPeriodicConfig)
        sdk.stateManager.enabled = true
        sdk.stateManager.sessionTrackingMode = .continuous
        sdk.stateManager.trackingMode = .continuous
        sdk.stateManager.isMoving = false
        sdk.stateManager.speedMotionState = SpeedMotionManager.SpeedMotionState.stationary.rawValue

        XCTAssertFalse(sdk.isReadyState, "precondition: killed-state launch has not called ready()")
        sdk.autoResumeTracking()
        XCTAssertFalse(sdk.stateManager.isMoving)

        let region = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            radius: 150.0,
            identifier: LocationEngine.stationaryExitRegionIdentifier)
        sdk.locationEngine.locationManager(stub, didExitRegion: region)

        XCTAssertTrue(sdk.stateManager.isMoving,
                      "stationary exit must wake a headless auto-resumed session even when isReady is false")
        XCTAssertTrue(sdk.locationEngine.isContinuousStreaming)
    }

    // MARK: - GeofenceManager isolation

    func testGeofenceManagerIgnoresStationaryExitRegionInCallbacksAndTeardown() {
        let config = ConfigManager()
        config.reset(nil)
        let events = RecordingGeofenceEventSender()
        let manager = GeofenceManager(configManager: config, eventSender: events)
        let stub = ExitFenceStubLocationManager()
        manager.locationManager = stub
        stub.delegate = manager

        let stationaryRegion = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            radius: 150.0,
            identifier: LocationEngine.stationaryExitRegionIdentifier)
        let hostAppRegion = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            radius: 200.0,
            identifier: "host.app.custom_region")
        stub.stubbedMonitoredRegions = [stationaryRegion, hostAppRegion]

        manager.locationManager(stub, didEnterRegion: stationaryRegion)
        manager.locationManager(stub, didExitRegion: stationaryRegion)
        manager.locationManager(stub, didDetermineState: .inside, for: stationaryRegion)
        manager.locationManager(stub, didEnterRegion: hostAppRegion)
        manager.locationManager(stub, didExitRegion: hostAppRegion)
        manager.locationManager(stub, didDetermineState: .inside, for: hostAppRegion)

        XCTAssertEqual(events.geofenceEventCount, 0,
                       "GeofenceManager must never emit user geofence events for unmanaged regions")

        manager.destroy()
        _ = manager.removeGeofences()
        XCTAssertTrue(stub.stopMonitoringCalls.isEmpty,
                      "destroy() and removeGeofences() must never unregister internal or host-app regions")
    }

    // MARK: - Cold-start periodic derived speed

    func testColdStartPeriodicFixComputesDerivedSpeedFromPersistedAnchor() {
        let (engine, stub, state) = makeIsolatedEngine(configOverrides: [
            "geo": ["maxImpliedSpeed": 80] as [String: Any],
            "motion": ["stationaryPeriodicAccuracy": 1] as [String: Any],
        ])
        let now = Date()
        state.lastPeriodicLatitude = 52.5200
        state.lastPeriodicLongitude = 13.4050
        state.lastPeriodicTime = now.addingTimeInterval(-100).timeIntervalSince1970

        var reportedSpeeds: [Double] = []
        engine.speedSink = { reportedSpeeds.append($0) }
        engine.switchToStationaryPeriodic()

        // ~200 m north in 100 s -> ~2.0 m/s, with CoreLocation reporting speed == -1.
        let coldFix = Self.sampleLocation(
            lat: 52.5218,
            lng: 13.4050,
            speed: -1.0,
            timestamp: now)
        engine.locationManager(stub, didUpdateLocations: [coldFix])

        let speed = try! XCTUnwrap(reportedSpeeds.last)
        XCTAssertGreaterThan(speed, 1.5,
                             "cold-start periodic fix with speed == -1 must derive speed from persisted anchor + time")
        XCTAssertLessThan(speed, 2.5)
    }

    func testIndoorJitterWithinHorizontalAccuracyDoesNotFabricateDerivedSpeed() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: [
            "geo": ["maxImpliedSpeed": 80, "distanceFilter": 15.0] as [String: Any],
            "motion": ["motionDetectionMode": 2] as [String: Any],
        ])
        var reportedSpeeds: [Double] = []
        engine.speedSink = { reportedSpeeds.append($0) }
        engine.start()

        let t0 = Date()
        let fix1 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            altitude: 0,
            horizontalAccuracy: 35,
            verticalAccuracy: 10,
            course: -1,
            speed: -1,
            timestamp: t0)
        // 27 m jump in 1 s, but combined horizontal accuracy is 35 + 55 = 90 m -> pure indoor drift.
        let fix2 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 52.52024, longitude: 13.4050),
            altitude: 0,
            horizontalAccuracy: 55,
            verticalAccuracy: 10,
            course: -1,
            speed: -1,
            timestamp: t0.addingTimeInterval(1.0))

        engine.locationManager(stub, didUpdateLocations: [fix1])
        engine.locationManager(stub, didUpdateLocations: [fix2])

        XCTAssertEqual(reportedSpeeds.last ?? -1, 0.0, accuracy: 0.001,
                       "overlapping indoor uncertainty circles must not synthesize a high derived speed")
    }

    // MARK: - Review regressions

    func testStopEndsSignificantChangesLeftOnByActivityModePark() {
        let (engine, stub, state) = makeIsolatedEngine(configOverrides: ["motion": ["motionDetectionMode": 0]])
        state.enabled = true
        state.sessionTrackingMode = .continuous
        engine.start()
        _ = engine.changePace(false)
        let before = stub.stopSlcCount
        state.enabled = false
        engine.stop()
        XCTAssertGreaterThan(stub.stopSlcCount, before)
        XCTAssertGreaterThan(stub.stopVisitsCount, 0)
    }

    func testMovingTrainWithCoarseFixesNeverReportsZeroSpeed() {
        for (accuracy, interval) in [(65.0, 1.0), (120.0, 5.0), (200.0, 10.0)] {
            let (engine, stub, _) = makeIsolatedEngine(configOverrides: [:])
            var speeds: [Double] = []
            engine.speedSink = { speeds.append($0) }
            let start = Date().addingTimeInterval(-9)
            // 30 m/s north, delivered as if each fix were current.
            for i in 0..<60 {
                let fix = Self.fix(
                    northMeters: 30.0 * interval * Double(i), accuracy: accuracy,
                    at: start.addingTimeInterval(interval * Double(i)))
                engine.locationManager(stub, didUpdateLocations: [fix])
            }
            XCTAssertFalse(speeds.isEmpty, "\(accuracy) m")
            // The first fix of a session has nothing to compare with.
            XCTAssertFalse(speeds.dropFirst().contains { $0 < 5 }, "\(accuracy) m: \(speeds)")
        }
    }

    func testSlowWalkWithCoarseFixesIsNotReportedAsStill() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: [:])
        var speeds: [Double] = []
        engine.speedSink = { speeds.append($0) }
        let start = Date().addingTimeInterval(-9)
        for i in 0..<60 {
            engine.locationManager(stub, didUpdateLocations: [
                Self.fix(northMeters: 14.0 * Double(i), accuracy: 65,
                         at: start.addingTimeInterval(10 * Double(i)))])
        }
        XCTAssertFalse(speeds.dropFirst().contains { $0 < 0.9 }, "\(speeds)")
    }

    func testAMinuteInsideTheErrorCirclesCountsAsStill() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: [:])
        var speeds: [Double] = []
        engine.speedSink = { speeds.append($0) }
        let start = Date()
        for second in stride(from: 0, through: 180, by: 10) {
            let fix = Self.fix(
                northMeters: second % 20 == 0 ? 0 : 27, accuracy: 45,
                at: start.addingTimeInterval(Double(second)))
            engine.locationManager(stub, didUpdateLocations: [fix])
        }
        XCTAssertEqual(speeds.last, 0)
        XCTAssertFalse(speeds.contains { $0 > 0 }, "\(speeds)")
    }

    func testRelaunchOutsideTheRegisteredFenceAsksForItInsteadOfMovingIt() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: [:])
        let old = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: 52.52, longitude: 13.405),
            radius: 150, identifier: LocationEngine.stationaryExitRegionIdentifier)
        stub.stubbedMonitoredRegions = [old]
        stub.stubbedLocation = Self.sampleLocation(lat: 52.53, lng: 13.405, speed: 0)
        XCTAssertTrue(engine.armStationaryExitFence())
        XCTAssertTrue(stub.startMonitoringCalls.isEmpty)
        XCTAssertTrue(stub.stopMonitoringCalls.isEmpty)
        XCTAssertEqual(stub.requestStateCalls.count, 1)
    }

    func testFenceIsNotArmedOnAnOldOrCoarseFix() {
        let (engine, stub, _) = makeIsolatedEngine(configOverrides: [:])
        stub.stubbedLocation = Self.sampleLocation(
            lat: 52.52, lng: 13.405, speed: 0, timestamp: Date().addingTimeInterval(-3600))
        XCTAssertFalse(engine.armStationaryExitFence())
        stub.stubbedLocation = Self.fix(northMeters: 0, accuracy: 900, at: Date())
        XCTAssertFalse(engine.armStationaryExitFence())
        XCTAssertNil(engine.armedStationaryExitRegion)
    }

    func testChangePaceWorksAfterHeadlessAutoResume() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.52, lng: 13.405, speed: 0)
        _ = sdk.configManager.setConfig(smartPeriodicConfig)
        sdk.stateManager.enabled = true
        sdk.stateManager.sessionTrackingMode = .continuous
        sdk.stateManager.trackingMode = .continuous
        sdk.stateManager.isMoving = false
        sdk.stateManager.speedMotionState = SpeedMotionManager.SpeedMotionState.stationary.rawValue
        var wakes: [String] = []
        sdk.onStationaryWake = { wakes.append($0) }
        defer { sdk.onStationaryWake = nil }

        sdk.autoResumeTracking()
        XCTAssertFalse(sdk.isReadyState)
        XCTAssertTrue(sdk.changePace(true))
        XCTAssertTrue(sdk.stateManager.isMoving)
        XCTAssertTrue(sdk.locationEngine.isContinuousStreaming)
        XCTAssertTrue(wakes.isEmpty)
    }

    func testStaleVisitDepartureDoesNotWake() {
        let sdk = TraceletSdk.shared
        let stub = sdk.locationEngine.locationManager as! ExitFenceStubLocationManager
        stub.stubbedLocation = Self.sampleLocation(lat: 52.52, lng: 13.405, speed: 0)
        sdk.ready(config: smartPeriodicConfig)
        sdk.start()
        sdk.switchToStationaryPeriodicForce()
        sdk.locationEngine.locationManager(stub, didVisit: StubVisit(
            coordinate: CLLocationCoordinate2D(latitude: 52.52, longitude: 13.405),
            departureDate: Date().addingTimeInterval(-3600)))
        XCTAssertFalse(sdk.stateManager.isMoving)
    }

    // MARK: - Launch options detection

    func testIsLocationLaunchHandlesBoolNSNumberAndNil() {
        XCTAssertFalse(TraceletSdk.isLocationLaunch(nil))
        XCTAssertFalse(TraceletSdk.isLocationLaunch([:]))
        #if canImport(UIKit)
        XCTAssertTrue(TraceletSdk.isLocationLaunch([UIApplication.LaunchOptionsKey.location: true]))
        XCTAssertTrue(TraceletSdk.isLocationLaunch([UIApplication.LaunchOptionsKey.location: NSNumber(value: 1)]))
        XCTAssertFalse(TraceletSdk.isLocationLaunch([UIApplication.LaunchOptionsKey.location: false]))
        XCTAssertFalse(TraceletSdk.isLocationLaunch([UIApplication.LaunchOptionsKey.location: NSNumber(value: 0)]))
        #endif
    }

    // MARK: - Helpers

    private func makeIsolatedEngine(
        configOverrides: [String: Any]
    ) -> (LocationEngine, ExitFenceStubLocationManager, StateManager) {
        let config = ConfigManager()
        config.reset(nil)
        _ = config.setConfig(configOverrides)
        let state = StateManager()
        state.reset()
        let engine = LocationEngine(
            configManager: config,
            stateManager: state,
            eventDispatcher: ExitFenceNoopEventSender())
        let stub = ExitFenceStubLocationManager()
        engine.locationManager = stub
        engine.regionMonitoringAvailable = { true }
        stub.delegate = engine
        return (engine, stub, state)
    }

    private static func fix(northMeters: Double, accuracy: Double, at date: Date) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 52.52 + northMeters / 111_320, longitude: 13.405),
            altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 10,
            course: -1, speed: -1, timestamp: date)
    }

    private static func sampleLocation(
        lat: Double,
        lng: Double,
        speed: Double,
        timestamp: Date = Date()
    ) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng),
            altitude: 0,
            horizontalAccuracy: 10,
            verticalAccuracy: 10,
            course: -1,
            speed: speed,
            timestamp: timestamp)
    }
}

// MARK: - Test doubles

private final class StubVisit: CLVisit {
    private let _coordinate: CLLocationCoordinate2D
    private let _departureDate: Date

    init(coordinate: CLLocationCoordinate2D, departureDate: Date) {
        _coordinate = coordinate
        _departureDate = departureDate
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("not implemented") }

    override var coordinate: CLLocationCoordinate2D { _coordinate }
    override var departureDate: Date { _departureDate }
}

private final class ExitFenceStubLocationManager: CLLocationManager {
    private var _allowsBackground = false
    var stubbedAuthorization: CLAuthorizationStatus = .authorizedAlways
    var stubbedLocation: CLLocation?
    var stubbedMonitoredRegions: Set<CLRegion> = []
    var startMonitoringCalls: [CLRegion] = []
    var stopMonitoringCalls: [CLRegion] = []
    var requestStateCalls: [CLRegion] = []
    var startVisitsCount = 0
    var stopVisitsCount = 0
    var startSlcCount = 0
    var stopSlcCount = 0

    override var allowsBackgroundLocationUpdates: Bool {
        get { _allowsBackground }
        set { _allowsBackground = newValue }
    }

    override var authorizationStatus: CLAuthorizationStatus { stubbedAuthorization }
    override var location: CLLocation? { stubbedLocation }
    override var monitoredRegions: Set<CLRegion> { stubbedMonitoredRegions }
    override var maximumRegionMonitoringDistance: CLLocationDistance { 10_000.0 }

    override func startUpdatingLocation() {}
    override func stopUpdatingLocation() {}
    override func requestLocation() {}
    override func startMonitoringSignificantLocationChanges() { startSlcCount += 1 }
    override func stopMonitoringSignificantLocationChanges() { stopSlcCount += 1 }

    override func startMonitoring(for region: CLRegion) {
        startMonitoringCalls.append(region)
        stubbedMonitoredRegions = stubbedMonitoredRegions.filter { $0.identifier != region.identifier }
        stubbedMonitoredRegions.insert(region)
    }

    override func stopMonitoring(for region: CLRegion) {
        stopMonitoringCalls.append(region)
        stubbedMonitoredRegions = stubbedMonitoredRegions.filter { $0.identifier != region.identifier }
    }

    override func requestState(for region: CLRegion) {
        requestStateCalls.append(region)
    }

    override func startMonitoringVisits() { startVisitsCount += 1 }
    override func stopMonitoringVisits() { stopVisitsCount += 1 }
}

private final class RecordingGeofenceEventSender: TraceletEventSending {
    var geofenceEventCount = 0
    func sendLocation(_ data: [String: Any]) {}
    func sendMotionChange(_ data: [String: Any]) {}
    func sendActivityChange(_ data: [String: Any]) {}
    func sendProviderChange(_ data: [String: Any]) {}
    func sendGeofence(_ data: [String: Any]) { geofenceEventCount += 1 }
    func sendGeofencesChange(_ data: [String: Any]) {}
    func sendHeartbeat(_ data: [String: Any]) {}
    func sendHttp(_ data: [String: Any]) {}
    func sendSchedule(_ data: [String: Any]) {}
    func sendPowerSaveChange(_ isPowerSave: Bool) {}
    func sendConnectivityChange(_ data: [String: Any]) {}
    func sendEnabledChange(_ enabled: Bool) {}
    func sendNotificationAction(_ data: [String: Any]) {}
    func sendAuthorization(_ data: [String: Any]) {}
    func sendWatchPosition(_ data: [String: Any]) {}
    func sendRemoteConfigEvent(_ data: [String: Any]) {}
    func sendTrip(_ data: [String: Any]) {}
    func sendBudgetAdjustment(_ data: [String: Any]) {}
    func sendSpeedMotionEvent(_ data: [String: Any]) {}
    func sendDrivingEvent(_ data: [String: Any]) {}
    func sendImpact(_ data: [String: Any]) {}
    func sendModeChange(_ data: [String: Any]) {}
    func hasListener(eventName: String) -> Bool { false }
}

private final class ExitFenceNoopEventSender: TraceletEventSending {
    func sendLocation(_ data: [String: Any]) {}
    func sendMotionChange(_ data: [String: Any]) {}
    func sendActivityChange(_ data: [String: Any]) {}
    func sendProviderChange(_ data: [String: Any]) {}
    func sendGeofence(_ data: [String: Any]) {}
    func sendGeofencesChange(_ data: [String: Any]) {}
    func sendHeartbeat(_ data: [String: Any]) {}
    func sendHttp(_ data: [String: Any]) {}
    func sendSchedule(_ data: [String: Any]) {}
    func sendPowerSaveChange(_ isPowerSave: Bool) {}
    func sendConnectivityChange(_ data: [String: Any]) {}
    func sendEnabledChange(_ enabled: Bool) {}
    func sendNotificationAction(_ data: [String: Any]) {}
    func sendAuthorization(_ data: [String: Any]) {}
    func sendWatchPosition(_ data: [String: Any]) {}
    func sendRemoteConfigEvent(_ data: [String: Any]) {}
    func sendTrip(_ data: [String: Any]) {}
    func sendBudgetAdjustment(_ data: [String: Any]) {}
    func sendSpeedMotionEvent(_ data: [String: Any]) {}
    func sendDrivingEvent(_ data: [String: Any]) {}
    func sendImpact(_ data: [String: Any]) {}
    func sendModeChange(_ data: [String: Any]) {}
    func hasListener(eventName: String) -> Bool { false }
}
