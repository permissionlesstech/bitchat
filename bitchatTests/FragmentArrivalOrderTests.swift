import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct FragmentArrivalOrderTests {

    @Test func total4Arrives_0_1_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_0_1_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_0_2_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_0_2_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_0_3_1_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 1, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_0_3_2_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 2, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_0_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_0_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_2_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_2_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_3_0_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 0, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_1_3_2_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 2, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_0_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_0_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_1_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_1_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_3_0_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 0, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_2_3_1_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 1, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_0_1_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 1, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_0_2_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 2, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_1_0_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 1, 0, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_1_2_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 1, 2, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_2_0_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 2, 0, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total4Arrives_3_2_1_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 2, 1, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 4),
                index: index,
                total: 4,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 4")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 4")
            }
        }
    }

    @Test func total5Arrives_0_1_2_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 2, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_1_2_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 2, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_1_3_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 3, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_1_3_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 3, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_1_4_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 4, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_1_4_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 1, 4, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_1_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 1, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_1_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 1, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_3_1_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 3, 1, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_3_4_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 3, 4, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_4_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 4, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_2_4_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 2, 4, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_1_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 1, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_1_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 1, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_2_1_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 2, 1, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_2_4_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 2, 4, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_4_1_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 4, 1, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_3_4_2_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 3, 4, 2, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_1_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 1, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_1_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 1, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_2_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 2, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_2_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 2, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_3_1_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 3, 1, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_0_4_3_2_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [0, 4, 3, 2, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_2_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 2, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_2_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 2, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_3_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 3, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_3_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 3, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_4_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 4, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_0_4_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 0, 4, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_0_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 0, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_0_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 0, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_3_0_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 3, 0, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_3_4_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 3, 4, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_4_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 4, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_2_4_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 2, 4, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_0_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 0, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_0_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 0, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_2_0_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 2, 0, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_2_4_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 2, 4, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_4_0_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 4, 0, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_3_4_2_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 3, 4, 2, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_0_2_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 0, 2, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_0_3_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 0, 3, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_2_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 2, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_2_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 2, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_3_0_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 3, 0, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_1_4_3_2_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [1, 4, 3, 2, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_1_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 1, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_1_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 1, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_3_1_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 3, 1, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_3_4_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 3, 4, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_4_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 4, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_0_4_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 0, 4, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_0_3_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 0, 3, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_0_4_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 0, 4, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_3_0_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 3, 0, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_3_4_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 3, 4, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_4_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 4, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_1_4_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 1, 4, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_0_1_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 0, 1, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_0_4_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 0, 4, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_1_0_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 1, 0, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_1_4_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 1, 4, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_4_0_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 4, 0, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_3_4_1_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 3, 4, 1, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_0_1_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 0, 1, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_0_3_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 0, 3, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_1_0_3() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 1, 0, 3]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_1_3_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 1, 3, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_3_0_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 3, 0, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_2_4_3_1_0() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [2, 4, 3, 1, 0]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_1_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 1, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_1_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 1, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_2_1_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 2, 1, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_2_4_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 2, 4, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_4_1_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 4, 1, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_0_4_2_1() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 0, 4, 2, 1]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_1_0_2_4() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 1, 0, 2, 4]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

    @Test func total5Arrives_3_1_0_4_2() {
        var buffer = BLEFragmentAssemblyBuffer()
        let order = [3, 1, 0, 4, 2]
        let expected = Data([0x10, 0x11, 0x12, 0x13, 0x14])
        for (step, index) in order.enumerated() {
            let header = BLEFragmentHeader(
                key: BLEFragmentKey(sender: 7, id: 5),
                index: index,
                total: 5,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([UInt8(0x10 + index)]),
                isBroadcastFragment: true
            )
            let result = buffer.append(header, maxInFlightAssemblies: 8)
            if step + 1 < order.count {
                guard case .stored = result else {
                    Issue.record("stored fragment missing for total 5")
                    return
                }
            } else if case let .complete(_, data, _) = result {
                #expect(data == expected)
            } else {
                Issue.record("assembly did not complete for total 5")
            }
        }
    }

}
