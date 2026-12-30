import Foundation
import Testing
@testable import bitchat

struct PrivateDeliveryAttemptTests {
    @Test
    func overlappingBridgeAndDirectPublishesHaveIndependentResults() throws {
        var attempt = PrivateDeliveryAttempt()
        let directToken = attempt.beginRelayPublish()
        let direct = try #require(directToken)
        let bridgeToken = attempt.beginBridgeDeposit(to: Data())
        let bridge = try #require(bridgeToken)
        #expect(attempt.beginRelayPublish() == nil)
        #expect(attempt.beginBridgeDeposit(to: Data()) == nil)
        let wrongBridge = attempt.finishBridgeDeposit(direct)
        #expect(!wrongBridge)
        let wrongRelay = attempt.finishRelayPublish(bridge, accepted: true)
        #expect(!wrongRelay)
        let directFailed = attempt.finishRelayPublish(direct, accepted: false)
        #expect(directFailed)
        #expect(attempt.needsRelayRetry)
        let bridgeFinished = attempt.finishBridgeDeposit(bridge)
        #expect(bridgeFinished)
        #expect(attempt.needsRelayRetry)

        let retryToken = attempt.beginRelayPublish()
        let retry = try #require(retryToken)
        #expect(!attempt.needsRelayRetry)
        let oldResult = attempt.finishRelayPublish(direct, accepted: true)
        #expect(!oldResult)
        #expect(attempt.isPublishing)
        let retryAccepted = attempt.finishRelayPublish(retry, accepted: true)
        #expect(retryAccepted)
        let duplicateResult = attempt.finishRelayPublish(retry, accepted: false)
        #expect(!duplicateResult)
        #expect(!attempt.isPublishing)
        #expect(!attempt.needsRelayRetry)
    }

    @Test
    func retiredCallbacksCannotMutateReplacement() throws {
        var attempt = PrivateDeliveryAttempt()
        let directToken = attempt.beginRelayPublish()
        let direct = try #require(directToken)
        let bridgeToken = attempt.beginBridgeDeposit(to: Data())
        let bridge = try #require(bridgeToken)
        attempt = PrivateDeliveryAttempt()
        let newDirectToken = attempt.beginRelayPublish()
        let newDirect = try #require(newDirectToken)
        let newBridgeToken = attempt.beginBridgeDeposit(to: Data())
        let newBridge = try #require(newBridgeToken)
        let staleDirect = attempt.finishRelayPublish(direct, accepted: false)
        #expect(!staleDirect)
        let staleBridge = attempt.finishBridgeDeposit(bridge)
        #expect(!staleBridge)
        let currentBridge = attempt.finishBridgeDeposit(newBridge)
        #expect(currentBridge)
        let currentDirect = attempt.finishRelayPublish(newDirect, accepted: true)
        #expect(currentDirect)
    }
}
