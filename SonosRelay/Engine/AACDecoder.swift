import AudioToolbox
import Foundation

/// Décodeur d'un paquet audio compressé → PCM 16 bits entrelacé.
nonisolated protocol AudioPacketDecoder: AnyObject {
    func decode(_ packet: Data) -> Data?
    /// Oublie l'état interne (échantillons en attente) : après un vidage, rien de l'ancienne piste ne doit ressortir.
    func reset()
}

extension AudioPacketDecoder {
    func reset() {}
}

extension ALACDecoder: AudioPacketDecoder {}

/// Code renvoyé par le rappel d'entrée quand l'unique paquet a été consommé (≠ fin de flux).
private nonisolated let noMoreInput: OSStatus = 0x6E6F6474 // 'nodt'

private nonisolated func aacInputProc(_ converter: AudioConverterRef,
                                      _ ioPackets: UnsafeMutablePointer<UInt32>,
                                      _ ioData: UnsafeMutablePointer<AudioBufferList>,
                                      _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                                      _ user: UnsafeMutableRawPointer?) -> OSStatus {
    let ctx = user!.assumingMemoryBound(to: ALACInputContext.self)
    // Signaler « pas de données pour l'instant » plutôt qu'une fin de flux, qui viderait l'état du décodeur.
    if ctx.pointee.used { ioPackets.pointee = 0; return noMoreInput }
    return alacInputProc(converter, ioPackets, ioData, outDesc, user)
}

/// Décodeur AAC-LC (AirPlay 2 « buffered » : trames brutes de 1024 échantillons, sans en-tête ADTS).
nonisolated final class AACDecoder: AudioPacketDecoder {
    private var converter: AudioConverterRef?
    private let channels: UInt32
    private let framesPerPacket: UInt32

    init?(sampleRate: Double = 44100, channels: UInt32 = 2, framesPerPacket: UInt32 = 1024) {
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        var input = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 2, mFramesPerPacket: 1, mBytesPerFrame: channels * 2,
            mChannelsPerFrame: channels, mBitsPerChannel: 16, mReserved: 0)
        guard AudioConverterNew(&input, &output, &converter) == noErr, converter != nil else { return nil }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    func reset() { if let converter { AudioConverterReset(converter) } }

    func decode(_ packet: Data) -> Data? {
        guard let converter, !packet.isEmpty else { return nil }
        let bytesPerFrame = Int(channels) * 2
        var out = Data(count: Int(framesPerPacket) * bytesPerFrame)
        var frames = framesPerPacket
        var input = packet
        let channels = self.channels
        let status: OSStatus = input.withUnsafeMutableBytes { inRaw in
            var ctx = ALACInputContext(ptr: inRaw.baseAddress!, size: UInt32(inRaw.count), used: false, channels: channels,
                                       desc: AudioStreamPacketDescription())
            return out.withUnsafeMutableBytes { outRaw in
                var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: channels, mDataByteSize: UInt32(outRaw.count), mData: outRaw.baseAddress))
                return withUnsafeMutablePointer(to: &ctx) {
                    AudioConverterFillComplexBuffer(converter, aacInputProc, $0, &frames, &abl, nil)
                }
            }
        }
        guard status == noErr || status == noMoreInput, frames > 0 else { return nil }
        out.removeSubrange(Int(frames) * bytesPerFrame..<out.count)
        return out
    }
}

/// PCM 16 bits gros-boutiste → petit-boutiste.
nonisolated final class PCMBigEndianDecoder: AudioPacketDecoder {
    func decode(_ packet: Data) -> Data? {
        var swapped = packet
        swapped.withUnsafeMutableBytes { raw in
            let u = raw.bindMemory(to: UInt16.self)
            for i in 0..<u.count { u[i] = UInt16(bigEndian: u[i]) }
        }
        return swapped
    }
}
