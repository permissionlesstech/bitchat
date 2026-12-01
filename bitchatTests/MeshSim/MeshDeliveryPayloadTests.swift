import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct MeshDeliveryPayloadTests {
    @Test func payload1Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 1, count: 1)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 3), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload1Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 1, count: 1)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 4), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload1Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 1, count: 1)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 5), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload1Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 1, count: 1)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 6), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload7Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 7, count: 7)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 9), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload7Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 7, count: 7)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 10), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload7Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 7, count: 7)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 11), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload7Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 7, count: 7)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 12), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload8Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 8, count: 8)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 10), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload8Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 8, count: 8)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 11), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload8Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 8, count: 8)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 12), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload8Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 8, count: 8)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 13), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload32Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 32, count: 32)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 34), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload32Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 32, count: 32)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 35), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload32Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 32, count: 32)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 36), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload32Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 32, count: 32)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 37), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload63Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 63, count: 63)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 65), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload63Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 63, count: 63)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 66), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload63Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 63, count: 63)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 67), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload63Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 63, count: 63)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 68), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload64Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 64, count: 64)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 66), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload64Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 64, count: 64)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 67), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload64Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 64, count: 64)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 68), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload64Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 64, count: 64)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 69), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload127Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 127, count: 127)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 129), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload127Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 127, count: 127)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 130), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload127Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 127, count: 127)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 131), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload127Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 127, count: 127)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 132), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload128Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 128, count: 128)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 130), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload128Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 128, count: 128)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 131), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload128Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 128, count: 128)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 132), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload128Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 128, count: 128)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 133), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload255Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 4, count: 255)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 257), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload255Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 4, count: 255)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 258), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload255Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 4, count: 255)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 259), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload255Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 4, count: 255)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 260), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload256Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 5, count: 256)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 258), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload256Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 5, count: 256)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 259), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload256Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 5, count: 256)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 260), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload256Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 5, count: 256)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 261), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload511Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 9, count: 511)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 513), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload511Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 9, count: 511)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 514), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload511Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 9, count: 511)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 515), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload511Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 9, count: 511)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 516), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload512Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 10, count: 512)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 514), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 1))
    }

    @Test func payload512Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 10, count: 512)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 515), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 2))
    }

    @Test func payload512Across4Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        let payload = Data(repeating: 10, count: 512)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 516), from: "n0")
        let far = sim.delivered(to: "n3")
        #expect(far.count == 1)
        #expect(far[0].hops == 3)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 3))
    }

    @Test func payload512Across5Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        let payload = Data(repeating: 10, count: 512)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 517), from: "n0")
        let far = sim.delivered(to: "n4")
        #expect(far.count == 1)
        #expect(far[0].hops == 4)
        #expect(far[0].packet.payload == payload)
        #expect(far[0].packet.ttl == UInt8(10 - 4))
    }

    @Test func payload1024Across2Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 2))
        let payload = Data(repeating: 7, count: 1024)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 1026), from: "n0")
        let far = sim.delivered(to: "n1")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.payload == payload)
    }

    @Test func payload2048Across3Nodes() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let payload = Data(repeating: 9, count: 2048)
        sim.broadcast(MeshDeliverySim.packet(from: 9, ttl: 10, payload: payload, timestamp: 2051), from: "n0")
        let far = sim.delivered(to: "n2")
        #expect(far.count == 1)
        #expect(far[0].hops == 2)
        #expect(far[0].packet.payload.count == 2048)
    }

}
