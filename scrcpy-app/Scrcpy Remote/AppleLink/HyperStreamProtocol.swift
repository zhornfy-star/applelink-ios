import Foundation

enum AlspConstants {
    static let magicServer: UInt16 = 0x414C
    static let magicClient: UInt16 = 0x4143
    static let serverHeaderSize = 24

    static let typeVideoData: UInt8 = 1
    static let typeVideoFec: UInt8 = 2
    static let typeAudioPcm: UInt8 = 3
    static let typePong: UInt8 = 4
    static let typeClipboard: UInt8 = 5

    static let flagConfig: UInt8 = 1 << 0
    static let flagKeyframe: UInt8 = 1 << 1
    static let flagHevc: UInt8 = 1 << 2
    static let flagHasFec: UInt8 = 1 << 3

    static let cmdTouch: UInt8 = 1
    static let cmdKey: UInt8 = 2
    static let cmdRequestIdr: UInt8 = 3
    static let cmdPing: UInt8 = 4
    static let cmdTextInput: UInt8 = 5
    static let cmdSetScreenPower: UInt8 = 6
    static let cmdSetOrientation: UInt8 = 7
    static let cmdStop: UInt8 = 8
}

struct AlspServerHeader {
    let type: UInt8
    let flags: UInt8
    let frameId: UInt32
    let fragIdx: UInt16
    let fragCount: UInt16
    let lastShardLen: UInt16
    let aux16: UInt16
    let timestampUs: Int64

    init?(data: Data) {
        guard data.count >= AlspConstants.serverHeaderSize else { return nil }
        let magic = data.readUInt16BE(at: 0)
        guard magic == AlspConstants.magicServer else { return nil }
        self.type = data[data.startIndex + 2]
        self.flags = data[data.startIndex + 3]
        self.frameId = data.readUInt32BE(at: 4)
        self.fragIdx = data.readUInt16BE(at: 8)
        self.fragCount = data.readUInt16BE(at: 10)
        self.lastShardLen = data.readUInt16BE(at: 12)
        self.aux16 = data.readUInt16BE(at: 14)
        self.timestampUs = data.readInt64BE(at: 16)
    }
}

struct AlspCompletedFrame {
    let frameId: UInt32
    let flags: UInt8
    let timestampUs: Int64
    let payload: Data
    let recoveredByFec: Bool
}

final class AlspFrameAssembler {
    private struct PendingFrame {
        let frameId: UInt32
        var flags: UInt8
        let fragCount: Int
        let lastShardLen: Int
        let timestampUs: Int64
        let createdAt: CFAbsoluteTime
        var shards: [Data?]
        var receivedDataCount: Int = 0
        var fecShard: Data?
    }

    private var pending: [UInt32: PendingFrame] = [:]
    private var lastCompletedFrameId: UInt32 = 0
    var onPacketLoss: (() -> Void)?

    func reset() {
        pending.removeAll()
        lastCompletedFrameId = 0
    }

    func feed(header: AlspServerHeader, payload: Data) -> AlspCompletedFrame? {
        guard header.fragCount > 0 else { return nil }
        if header.frameId <= lastCompletedFrameId && lastCompletedFrameId != 0 {
            return nil
        }

        let fragCount = Int(header.fragCount)
        let fragIdx = Int(header.fragIdx)
        let lastLen = Int(header.lastShardLen)

        var frame = pending[header.frameId] ?? PendingFrame(
            frameId: header.frameId,
            flags: header.flags,
            fragCount: fragCount,
            lastShardLen: lastLen,
            timestampUs: header.timestampUs,
            createdAt: CFAbsoluteTimeGetCurrent(),
            shards: Array(repeating: nil, count: fragCount),
            receivedDataCount: 0,
            fecShard: nil
        )
        frame.flags |= header.flags

        if header.type == AlspConstants.typeVideoData {
            guard fragIdx >= 0, fragIdx < fragCount else { return nil }
            if frame.shards[fragIdx] == nil {
                frame.shards[fragIdx] = payload
                frame.receivedDataCount += 1
            }
        } else if header.type == AlspConstants.typeVideoFec {
            frame.fecShard = payload
        } else {
            return nil
        }

        if frame.receivedDataCount == frame.fragCount {
            var assembled = Data()
            for idx in 0..<frame.fragCount {
                if let part = frame.shards[idx] {
                    assembled.append(part)
                }
            }
            completeAndPrune(frameId: header.frameId)
            return AlspCompletedFrame(
                frameId: header.frameId,
                flags: frame.flags,
                timestampUs: frame.timestampUs,
                payload: assembled,
                recoveredByFec: false
            )
        }

        if frame.receivedDataCount == frame.fragCount - 1, let fec = frame.fecShard {
            if let recovered = recoverMissingShard(shards: frame.shards, fec: fec, lastShardLen: frame.lastShardLen) {
                var assembled = Data()
                for idx in 0..<frame.fragCount {
                    if let part = frame.shards[idx] {
                        assembled.append(part)
                    } else {
                        assembled.append(recovered)
                    }
                }
                completeAndPrune(frameId: header.frameId)
                return AlspCompletedFrame(
                    frameId: header.frameId,
                    flags: frame.flags,
                    timestampUs: frame.timestampUs,
                    payload: assembled,
                    recoveredByFec: true
                )
            }
        }

        pending[header.frameId] = frame
        if pending.count > 8 {
            if let oldestId = pending.keys.min() {
                pending.removeValue(forKey: oldestId)
                onPacketLoss?()
            }
        }
        return nil
    }

    private func completeAndPrune(frameId: UInt32) {
        pending.removeValue(forKey: frameId)
        lastCompletedFrameId = frameId
        let now = CFAbsoluteTimeGetCurrent()
        let staleIds = pending.compactMap { (id, f) -> UInt32? in
            if frameId > id + 2 || (now - f.createdAt) > 0.025 {
                return id
            }
            return nil
        }
        if !staleIds.isEmpty {
            for id in staleIds {
                pending.removeValue(forKey: id)
            }
            onPacketLoss?()
        }
    }

    private func recoverMissingShard(shards: [Data?], fec: Data, lastShardLen: Int) -> Data? {
        var missingIdx = -1
        for i in 0..<shards.count {
            if shards[i] == nil {
                if missingIdx != -1 { return nil }
                missingIdx = i
            }
        }
        guard missingIdx != -1 else { return nil }

        let outLen = (missingIdx == shards.count - 1) ? lastShardLen : fec.count
        guard outLen > 0, outLen <= fec.count else { return nil }

        var out = [UInt8](fec.prefix(outLen))
        for i in 0..<shards.count where i != missingIdx {
            guard let shard = shards[i] else { return nil }
            let limit = min(outLen, shard.count)
            shard.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for b in 0..<limit {
                    out[b] ^= ptr[b]
                }
            }
        }
        return Data(out)
    }
}

enum AlspControlBuilder {
    static func touch(
        actionMasked: UInt8,
        actionIndex: UInt8,
        pointers: [(id: UInt8, action: UInt8, normX: Float, normY: Float)]
    ) -> Data {
        let count = min(pointers.count, 10)
        var data = Data(capacity: 8 + count * 12)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdTouch)
        data.append(0)
        data.append(actionMasked)
        data.append(actionIndex)
        data.append(UInt8(count))
        data.append(0)
        for i in 0..<count {
            let p = pointers[i]
            data.append(p.id)
            data.append(p.action)
            data.appendUInt16BE(0)
            data.appendFloat32BE(p.normX)
            data.appendFloat32BE(p.normY)
        }
        return data
    }

    static func key(keyCode: Int32, action: Int32) -> Data {
        var data = Data(capacity: 12)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdKey)
        data.append(0)
        data.appendInt32BE(keyCode)
        data.appendInt32BE(action)
        return data
    }

    static func requestIdr() -> Data {
        var data = Data(capacity: 4)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdRequestIdr)
        data.append(0)
        return data
    }

    static func ping(clientTimeUs: Int64) -> Data {
        var data = Data(capacity: 12)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdPing)
        data.append(0)
        data.appendInt64BE(clientTimeUs)
        return data
    }

    static func textInput(_ text: String) -> Data {
        let utf8 = Data(text.utf8.prefix(65535))
        var data = Data(capacity: 6 + utf8.count)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdTextInput)
        data.append(0)
        data.appendUInt16BE(UInt16(utf8.count))
        data.append(utf8)
        return data
    }

    static func setScreenPower(mode: UInt8) -> Data {
        var data = Data(capacity: 4)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdSetScreenPower)
        data.append(mode)
        return data
    }

    static func setOrientation(landscape: Bool) -> Data {
        var data = Data(capacity: 4)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdSetOrientation)
        data.append(landscape ? 1 : 0)
        return data
    }

    static func stop() -> Data {
        var data = Data(capacity: 4)
        data.appendUInt16BE(AlspConstants.magicClient)
        data.append(AlspConstants.cmdStop)
        data.append(0)
        return data
    }
}

extension Data {
    func readUInt16BE(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return (UInt16(self[i]) << 8) | UInt16(self[i + 1])
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16) | (UInt32(self[i + 2]) << 8) | UInt32(self[i + 3])
    }

    func readInt64BE(at offset: Int) -> Int64 {
        let i = startIndex + offset
        var val: UInt64 = 0
        for b in 0..<8 {
            val = (val << 8) | UInt64(self[i + b])
        }
        return Int64(bitPattern: val)
    }

    mutating func appendUInt16BE(_ v: UInt16) {
        append(UInt8((v >> 8) & 0xFF))
        append(UInt8(v & 0xFF))
    }

    mutating func appendInt32BE(_ v: Int32) {
        let u = UInt32(bitPattern: v)
        append(UInt8((u >> 24) & 0xFF))
        append(UInt8((u >> 16) & 0xFF))
        append(UInt8((u >> 8) & 0xFF))
        append(UInt8(u & 0xFF))
    }

    mutating func appendInt64BE(_ v: Int64) {
        let u = UInt64(bitPattern: v)
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8((u >> shift) & 0xFF))
        }
    }

    mutating func appendFloat32BE(_ v: Float) {
        let bits = v.bitPattern
        appendInt32BE(Int32(bitPattern: bits))
    }
}
