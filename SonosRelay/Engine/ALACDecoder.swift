import AudioToolbox
import Foundation

/// Paramètres ALAC annoncés dans la ligne `a=fmtp` du SDP.
nonisolated struct ALACConfig {
    var frameLength: UInt32 = 352
    var compatibleVersion: UInt8 = 0
    var bitDepth: UInt8 = 16
    var pb: UInt8 = 40
    var mb: UInt8 = 10
    var kb: UInt8 = 14
    var channels: UInt8 = 2
    var maxRun: UInt16 = 255
    var maxFrameBytes: UInt32 = 0
    var avgBitRate: UInt32 = 0
    var sampleRate: UInt32 = 44100

    /// `fmtp:96 352 0 16 40 10 14 2 255 0 0 44100`
    init?(fmtp: String) {
        let v = fmtp.split(separator: " ").compactMap { UInt32($0) }
        guard v.count >= 12 else { return nil }
        frameLength = v[1]; compatibleVersion = UInt8(truncatingIfNeeded: v[2]); bitDepth = UInt8(truncatingIfNeeded: v[3])
        pb = UInt8(truncatingIfNeeded: v[4]); mb = UInt8(truncatingIfNeeded: v[5]); kb = UInt8(truncatingIfNeeded: v[6])
        channels = UInt8(truncatingIfNeeded: v[7]); maxRun = UInt16(truncatingIfNeeded: v[8])
        maxFrameBytes = v[9]; avgBitRate = v[10]; sampleRate = v[11]
    }
    init() {}

    var specificConfig: Data {
        var d = Data()
        func be32(_ x: UInt32) { d.append(contentsOf: [UInt8(x >> 24), UInt8((x >> 16) & 255), UInt8((x >> 8) & 255), UInt8(x & 255)]) }
        be32(frameLength)
        d.append(contentsOf: [compatibleVersion, bitDepth, pb, mb, kb, channels])
        d.append(contentsOf: [UInt8(maxRun >> 8), UInt8(maxRun & 255)])
        be32(maxFrameBytes); be32(avgBitRate); be32(sampleRate)
        return d
    }

    /// Cookie complet : 'frma' + 'alac' + terminateur.
    var magicCookie: Data {
        func atom(_ type: String, _ payload: Data) -> Data {
            var d = Data()
            let size = UInt32(8 + payload.count)
            d.append(contentsOf: [UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
            d.append(Data(type.utf8)); d.append(payload)
            return d
        }
        var cfg = Data([0, 0, 0, 0]); cfg.append(specificConfig)
        return atom("frma", Data("alac".utf8)) + atom("alac", cfg) + Data([0, 0, 0, 8, 0, 0, 0, 0])
    }
}

private nonisolated struct ALACInputContext {
    var ptr: UnsafeMutableRawPointer
    var size: UInt32
    var used: Bool
    var channels: UInt32
    var desc: AudioStreamPacketDescription
}

private nonisolated func alacInputProc(_ converter: AudioConverterRef,
                                       _ ioPackets: UnsafeMutablePointer<UInt32>,
                                       _ ioData: UnsafeMutablePointer<AudioBufferList>,
                                       _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                                       _ user: UnsafeMutableRawPointer?) -> OSStatus {
    let ctx = user!.assumingMemoryBound(to: ALACInputContext.self)
    if ctx.pointee.used { ioPackets.pointee = 0; return noErr }
    ctx.pointee.used = true
    ctx.pointee.desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: ctx.pointee.size)
    ioPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers = AudioBuffer(mNumberChannels: ctx.pointee.channels, mDataByteSize: ctx.pointee.size, mData: ctx.pointee.ptr)
    if let outDesc {
        let off = MemoryLayout<ALACInputContext>.offset(of: \.desc)!
        outDesc.pointee = UnsafeMutableRawPointer(ctx).advanced(by: off).assumingMemoryBound(to: AudioStreamPacketDescription.self)
    }
    return noErr
}

/// Décodeur ALAC (AudioToolbox) : un paquet RTP → PCM 16 bits entrelacé.
nonisolated final class ALACDecoder {
    private var converter: AudioConverterRef?
    private let config: ALACConfig
    private let bytesPerFrame: Int

    init?(config: ALACConfig) {
        self.config = config
        let ch = UInt32(config.channels)
        bytesPerFrame = Int(ch) * 2
        var input = AudioStreamBasicDescription(
            mSampleRate: Float64(config.sampleRate), mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: config.bitDepth == 16 ? 1 : 2, mBytesPerPacket: 0, mFramesPerPacket: config.frameLength,
            mBytesPerFrame: 0, mChannelsPerFrame: ch, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Float64(config.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: ch * 2, mFramesPerPacket: 1, mBytesPerFrame: ch * 2,
            mChannelsPerFrame: ch, mBitsPerChannel: 16, mReserved: 0)
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        let cookie = config.magicCookie
        var status = cookie.withUnsafeBytes { AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), $0.baseAddress!) }
        if status != noErr {
            let raw = config.specificConfig
            status = raw.withUnsafeBytes { AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(raw.count), $0.baseAddress!) }
        }
        guard status == noErr else { return nil }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    func decode(_ packet: Data) -> Data? {
        guard let converter, !packet.isEmpty else { return nil }
        var out = Data(count: Int(config.frameLength) * bytesPerFrame)
        var frames = config.frameLength
        var input = packet
        let channels = UInt32(config.channels)
        let status: OSStatus = input.withUnsafeMutableBytes { inRaw in
            var ctx = ALACInputContext(ptr: inRaw.baseAddress!, size: UInt32(inRaw.count), used: false, channels: channels,
                                       desc: AudioStreamPacketDescription())
            return out.withUnsafeMutableBytes { outRaw in
                var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: channels, mDataByteSize: UInt32(outRaw.count), mData: outRaw.baseAddress))
                return withUnsafeMutablePointer(to: &ctx) {
                    AudioConverterFillComplexBuffer(converter, alacInputProc, $0, &frames, &abl, nil)
                }
            }
        }
        guard status == noErr, frames > 0 else { return nil }
        out.removeSubrange(Int(frames) * bytesPerFrame..<out.count)
        return out
    }
}
