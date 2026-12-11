import Foundation
import Testing

@testable import PitonKit

private let later = ContinuousClock.now + .seconds(1)

@Test func theLinkIsConnectedOnlyWhenReady() {
    let link = Store.Link.connecting(attempt: 1)
    #expect(!link.isConnected)
    #expect(link.next(.ready) == .connected)
    #expect(link.next(.ready).isConnected)
}

@Test func aQuietConnectionIsUnresponsiveUntilItAnswersOrEnds() {
    let connected = Store.Link.connected
    let quiet = connected.next(.unresponsive)
    #expect(quiet == .unresponsive)
    #expect(!quiet.isConnected)
    #expect(quiet.next(.responsive) == .connected)
    #expect(quiet.next(.ended(error: "lost", attempt: 1, at: later)) == .retrying(error: "lost", attempt: 1, at: later))
    // Only a connected link goes quiet; one still connecting stays as it is.
    #expect(Store.Link.connecting(attempt: 2).next(.unresponsive) == .connecting(attempt: 2))
}

@Test func noNetworkIsOfflineUntilItsBack() {
    for link in [
        Store.Link.connecting(attempt: 1), .connected, .unresponsive, .retrying(error: "e", attempt: 2, at: later),
    ] {
        #expect(link.next(.pathLost) == .offline)
    }
    let offline = Store.Link.offline
    #expect(offline.next(.connecting(attempt: 1)) == .offline, "no attempt without a network")
    #expect(offline.next(.ended(error: "e", attempt: 1, at: later)) == .offline)
    #expect(offline.next(.pathRestored) == .connecting(attempt: 1))
    #expect(Store.Link.connected.next(.pathRestored) == .connected)
}

@Test func retryDelaysGrowWithJitter() {
    #expect(Store.retryDelay(failures: 1, jitter: 0) == .milliseconds(500))
    #expect(Store.retryDelay(failures: 3, jitter: 0) == .seconds(2))
    #expect(Store.retryDelay(failures: 20, jitter: 0) == .seconds(15))
    #expect(Store.retryDelay(failures: 1, jitter: 0.2) == .milliseconds(600))
    #expect(Store.retryDelay(failures: 1, jitter: -0.2) == .milliseconds(400))
}
