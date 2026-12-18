//
//  EasyTrafficTests.swift
//  EasyTrafficTests
//
//  Created by Aditya Vaswani on 6/30/24.
//

import XCTest
import CoreLocation
@testable import EasyTraffic

final class EasyTrafficTests: XCTestCase {

    override func setUpWithError() throws {
    }

    override func tearDownWithError() throws {
    }

    func testAverageStopDurationUsesRecordedDurations() {
        var drive = Drive(userId: UUID(), familyId: nil)
        drive.events = [
            StopSignEvent(didFullStop: true, stopDuration: 4, confidence: 0.9),
            StopSignEvent(didFullStop: false, stopDuration: nil, confidence: 0.9),
            StopSignEvent(didFullStop: true, stopDuration: 2, confidence: 0.9)
        ]

        XCTAssertEqual(drive.summary.averageStopDuration, 3, accuracy: 0.001)
        XCTAssertEqual(drive.summary.totalStopSigns, 3)
        XCTAssertEqual(drive.summary.rollingStops, 1)
    }

    func testAverageStopDurationWithoutMeasurementsIsZero() {
        var drive = Drive(userId: UUID(), familyId: nil)
        XCTAssertEqual(drive.summary.averageStopDuration, 0)

        drive.events = [
            StopSignEvent(didFullStop: false, stopDuration: nil, confidence: 0.9)
        ]
        XCTAssertEqual(drive.summary.averageStopDuration, 0)
    }

    @MainActor
    func testInitialStationaryReadingStartsStopTimer() {
        let detector = MotionDetector()
        XCTAssertNil(detector.stopDuration)

        detector.handleStateChange(isStopped: true)

        XCTAssertFalse(detector.isMoving)
        XCTAssertNotNil(detector.stopDuration)
        XCTAssertFalse(detector.didFullStop)
    }

    @MainActor
    func testStationaryReadingsPreserveTimerAndMovementClearsIt() {
        let detector = MotionDetector()
        detector.handleStateChange(isStopped: true)
        let initialDuration = detector.stopDuration!

        detector.handleStateChange(isStopped: true)
        XCTAssertGreaterThanOrEqual(detector.stopDuration!, initialDuration)

        detector.handleStateChange(isStopped: false)
        XCTAssertTrue(detector.isMoving)
        XCTAssertNil(detector.stopDuration)
        XCTAssertFalse(detector.didFullStop)
    }

    @MainActor
    func testStoppingMonitoringClearsStationaryTimer() {
        let detector = MotionDetector()
        detector.handleStateChange(isStopped: true)
        XCTAssertNotNil(detector.stopDuration)

        detector.stopMonitoring()

        XCTAssertNil(detector.stopDuration)
        XCTAssertFalse(detector.didFullStop)
        XCTAssertFalse(detector.isMoving)
    }

    @MainActor
    func testStoppingMonitoringClearsMovementAndSpeed() {
        let detector = MotionDetector()
        detector.currentSpeed = 5
        detector.handleStateChange(isStopped: false)

        detector.stopMonitoring()

        XCTAssertFalse(detector.isMoving)
        XCTAssertEqual(detector.currentSpeed, 0)
        XCTAssertNil(detector.stopDuration)
    }

    func testDeduperUsesAnnouncementCategoryInsteadOfModelLabel() {
        let deduper = Deduper()
        let detection = DetectedObject(
            bbox: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3),
            confidence: 0.9, label: "3", timestamp: Date()
        )

        XCTAssertTrue(deduper.isNewObject(detection, label: "stop_sign"))
        XCTAssertFalse(deduper.isNewObject(detection, label: "stop_sign"))
        XCTAssertTrue(deduper.isNewObject(detection, label: "other_sign"))
        XCTAssertFalse(deduper.isNewObject(detection, label: "other_sign"))
    }

    func testDeduperRemembersCategoryAfterSpatiallyNewDetection() {
        let deduper = Deduper()
        let first = DetectedObject(
            bbox: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
            confidence: 0.9, label: "3", timestamp: Date()
        )
        let second = DetectedObject(
            bbox: CGRect(x: 0.7, y: 0.7, width: 0.2, height: 0.2),
            confidence: 0.9, label: "3", timestamp: Date()
        )

        XCTAssertTrue(deduper.isNewObject(first, label: "stop_sign"))
        XCTAssertTrue(deduper.isNewObject(second, label: "stop_sign"))
        XCTAssertFalse(deduper.isNewObject(second, label: "stop_sign"))
    }

    @MainActor
    func testStoppingMonitoringCancelsPendingStopCheck() async {
        let detector = MotionDetector()
        let staleCheck = expectation(description: "Ended drive must not receive a stop result")
        staleCheck.isInverted = true
        detector.checkIfStoppedAtStopSign { _, _ in
            staleCheck.fulfill()
        }

        detector.stopMonitoring()

        await fulfillment(of: [staleCheck], timeout: 3)
        XCTAssertNil(detector.stopDuration)
    }

    @MainActor
    func testNewStopCheckCompletesAfterReset() async {
        let detector = MotionDetector()
        detector.reset()
        detector.handleStateChange(isStopped: true)
        let completed = expectation(description: "Current stop check completes")
        detector.checkIfStoppedAtStopSign { didStop, duration in
            XCTAssertTrue(didStop)
            XCTAssertGreaterThanOrEqual(duration ?? 0, 2)
            completed.fulfill()
        }

        await fulfillment(of: [completed], timeout: 4)
        XCTAssertTrue(detector.didFullStop)
    }

    @MainActor
    func testResetRejectsQueuedLocationUpdate() async {
        let detector = MotionDetector()
        detector.startMonitoring()
        defer { detector.stopMonitoring() }
        let manager = CLLocationManager()
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 34.4, longitude: -119.8),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 8, timestamp: Date()
        )
        detector.locationManager(manager, didUpdateLocations: [location])
        detector.reset()
        let drained = expectation(description: "Queued location update processed")
        DispatchQueue.main.async { drained.fulfill() }

        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(detector.currentSpeed, 0)
        XCTAssertNil(detector.currentLocation)
    }

    @MainActor
    func testLocationUpdateAfterResetIsAccepted() async {
        let detector = MotionDetector()
        detector.startMonitoring()
        defer { detector.stopMonitoring() }
        detector.reset()
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 34.4, longitude: -119.8),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 8, timestamp: Date()
        )
        detector.locationManager(CLLocationManager(), didUpdateLocations: [location])
        let drained = expectation(description: "Current location update processed")
        DispatchQueue.main.async { drained.fulfill() }

        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(detector.currentSpeed, 8)
        XCTAssertEqual(detector.currentLocation?.latitude, 34.4)
        XCTAssertEqual(detector.currentLocation?.longitude, -119.8)
    }

    @MainActor
    func testResetClearsLocationFromPreviousDrive() {
        let detector = MotionDetector()
        detector.currentLocation = CLLocationCoordinate2D(latitude: 34.4, longitude: -119.8)

        detector.reset()

        XCTAssertNil(detector.currentLocation)
    }

    @MainActor
    func testLocationCallbackAfterMonitoringStopsIsIgnored() async {
        let detector = MotionDetector()
        detector.startMonitoring()
        detector.stopMonitoring()
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 34.4, longitude: -119.8),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 8, timestamp: Date()
        )
        detector.locationManager(CLLocationManager(), didUpdateLocations: [location])
        let drained = expectation(description: "Late location callback processed")
        DispatchQueue.main.async { drained.fulfill() }

        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(detector.currentSpeed, 0)
        XCTAssertNil(detector.currentLocation)
        XCTAssertNil(detector.stopDuration)
    }

    func testAvailableProfilesIncludesLocalOnlyUsers() {
        let saved = User(name: "Saved")
        let profiles = ProfileSelectionView.availableProfiles(firebaseUsers: [], localUsers: [saved])
        XCTAssertEqual(profiles.map { $0.id }, [saved.id])
    }

    func testAvailableProfilesPrefersFirebaseCopyAndKeepsLocalOnlyUsers() {
        let id = UUID()
        let cloud = User(id: id, name: "Updated")
        let cached = User(id: id, name: "Old")
        let local = User(name: "Local")
        let profiles = ProfileSelectionView.availableProfiles(
            firebaseUsers: [cloud], localUsers: [cached, local]
        )
        XCTAssertEqual(profiles.map { $0.id }, [id, local.id])
        XCTAssertEqual(profiles.first?.name, "Updated")
    }

    @MainActor
    func testDeletingLocalOnlyProfileRemovesSavedCopy() throws {
        let manager = UserManager.shared
        let previousUsers = manager.users
        let previousCurrentUser = manager.currentUser
        let defaults = UserDefaults.standard
        let savedUsers = defaults.object(forKey: "saved_users")
        let savedSelection = defaults.object(forKey: "current_user_id")
        defer {
            manager.users = previousUsers
            manager.currentUser = previousCurrentUser
            defaults.set(savedUsers, forKey: "saved_users")
            defaults.set(savedSelection, forKey: "current_user_id")
        }
        let local = manager.createUser(name: "Local deletion test")
        XCTAssertNotNil(manager.getUser(by: local.id))

        ProfileSelectionView().deleteUser(local)

        XCTAssertNil(manager.getUser(by: local.id))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try XCTUnwrap(defaults.data(forKey: "saved_users"))
        let persisted = try decoder.decode([UserManager.StoredUser].self, from: data).map { $0.user }
        XCTAssertFalse(persisted.contains { $0.id == local.id })
    }

    @MainActor
    func testEditingLocalOnlyProfilePersistsChanges() async throws {
        let manager = UserManager.shared
        let previousUsers = manager.users
        let previousCurrentUser = manager.currentUser
        let defaults = UserDefaults.standard
        let savedUsers = defaults.object(forKey: "saved_users")
        let savedSelection = defaults.object(forKey: "current_user_id")
        defer {
            manager.users = previousUsers
            manager.currentUser = previousCurrentUser
            defaults.set(savedUsers, forKey: "saved_users")
            defaults.set(savedSelection, forKey: "current_user_id")
        }
        var local = manager.createUser(name: "Before")
        local.name = "After"
        local.email = "local@example.com"

        try await AddEditUserView(mode: .edit(local)).updateProfile(local)

        XCTAssertEqual(manager.getUser(by: local.id)?.name, "After")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try XCTUnwrap(defaults.data(forKey: "saved_users"))
        let persisted = try decoder.decode([UserManager.StoredUser].self, from: data).map { $0.user }
        let edited = try XCTUnwrap(persisted.first { $0.id == local.id })
        XCTAssertEqual(edited.name, "After")
        XCTAssertEqual(edited.email, "local@example.com")
    }

    func testLocalUserRoundTripPreservesProfileFields() throws {
        let created = Date(timeIntervalSince1970: 1000)
        let active = Date(timeIntervalSince1970: 2000)
        let family = UUID()
        var user = User(name: "Saved", email: "saved@example.com", role: .child,
                        familyId: family, createdAt: created, lastActive: active)
        user.documentId = "firestore-document"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(UserManager.StoredUser(user))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(UserManager.StoredUser.self, from: data).user
        XCTAssertEqual(restored.id, user.id)
        XCTAssertEqual(restored.name, user.name)
        XCTAssertEqual(restored.email, user.email)
        XCTAssertEqual(restored.role, .child)
        XCTAssertEqual(restored.familyId, family)
        XCTAssertEqual(restored.createdAt, created)
        XCTAssertEqual(restored.lastActive, active)
        XCTAssertNil(restored.documentId)
    }

    @MainActor
    func testSelectingUncachedProfileSavesProfileAndSelection() throws {
        let manager = UserManager.shared
        let previousUsers = manager.users
        let previousCurrentUser = manager.currentUser
        let defaults = UserDefaults.standard
        let savedUsers = defaults.object(forKey: "saved_users")
        let savedSelection = defaults.object(forKey: "current_user_id")
        defer {
            manager.users = previousUsers
            manager.currentUser = previousCurrentUser
            defaults.set(savedUsers, forKey: "saved_users")
            defaults.set(savedSelection, forKey: "current_user_id")
        }
        let cloud = User(name: "Cloud profile")
        manager.setCurrentUser(cloud)
        manager.setCurrentUser(cloud)

        XCTAssertEqual(manager.users.filter { $0.id == cloud.id }.count, 1)
        XCTAssertEqual(manager.currentUser?.id, cloud.id)
        XCTAssertEqual(defaults.string(forKey: "current_user_id"), cloud.id.uuidString)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try XCTUnwrap(defaults.data(forKey: "saved_users"))
        let profiles = try decoder.decode([UserManager.StoredUser].self, from: data)
        XCTAssertEqual(profiles.filter { $0.id == cloud.id }.count, 1)
        XCTAssertEqual(profiles.first { $0.id == cloud.id }?.name, cloud.name)
    }

    func testExample() throws {
  
    }

    func testPerformanceExample() throws {
        self.measure {
        }
    }

}
