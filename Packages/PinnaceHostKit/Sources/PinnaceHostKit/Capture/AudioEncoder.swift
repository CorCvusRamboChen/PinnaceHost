import AVFoundation
import CoreMedia
import Foundation
import os
import PinnaceProtocol
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Encodes the Mac's sound as the phone plays it: AAC-ELD, 48 kHz stereo, 480 samples a packet. Once the Mac has been
/// silent for `silenceAfter`, one empty packet says so and nothing follows until there is sound again.
final class AudioEncoder {
  private let output: AVAudioFormat
  private var converter: AVAudioConverter?
  private var waiting: [AVAudioPCMBuffer] = []
  /// Frames of digital silence in a row. ScreenCaptureKit goes on capturing zeros while nothing plays, and 100 packets
  /// a second of them would cost more in headers than in sound.
  private var silentFrames = 0
  /// 100 ms. A shorter pause goes out as usual, a few bytes a packet, so the phone's decoder has rung out on silence
  /// by the time the empty packet comes.
  private static let silenceAfter = 4800

  init?() {
    var description = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
    guard let output = AVAudioFormat(streamDescription: &description) else { return nil }
    self.output = output
  }

  /// The packets `sample`'s sound completes.
  func encode(_ sample: CMSampleBuffer) -> [Data] {
    guard let pcm = Self.pcm(sample) else { return [] }
    let wasSilent = silentFrames >= Self.silenceAfter
    silentFrames = Self.isSilent(pcm) ? silentFrames + Int(pcm.frameLength) : 0
    if silentFrames >= Self.silenceAfter {
      guard !wasSilent else { return [] }
      // What the encoder still holds is silence too. It starts afresh with the sound, as the phone's decoder does.
      waiting.removeAll()
      converter?.reset()
      return [Data()]
    }
    if converter == nil {
      converter = AVAudioConverter(from: pcm.format, to: output)
      converter?.bitRate = 128_000
      // Averaged over time, the bitrate keeps to 128 kbps while a quiet moment takes a few bytes a packet. Constant
      // spends the full 128 on silence too; variable ignores the bitrate and goes past it on music.
      converter?.bitRateStrategy = AVAudioBitRateStrategy_LongTermAverage
    }
    guard let converter else { return [] }
    waiting.append(pcm)
    var packets: [Data] = []
    while true {
      let packet = AVAudioCompressedBuffer(
        format: output, packetCapacity: 1, maximumPacketSize: max(converter.maximumOutputPacketSize, 1536)
      )
      let status = converter.convert(to: packet, error: nil) { _, inputStatus in
        guard !self.waiting.isEmpty else {
          inputStatus.pointee = .noDataNow
          return nil
        }
        inputStatus.pointee = .haveData
        return self.waiting.removeFirst()
      }
      guard status == .haveData, packet.packetCount > 0 else { return packets }
      packets.append(Data(bytes: packet.data, count: Int(packet.byteLength)))
    }
  }

  private static func isSilent(_ pcm: AVAudioPCMBuffer) -> Bool {
    (0..<Int(pcm.format.channelCount)).allSatisfy { channel in
      UnsafeBufferPointer(start: pcm.floatChannelData![channel], count: Int(pcm.frameLength)).allSatisfy { $0 == 0 }
    }
  }

  /// A copy of `sample`'s sound, which ScreenCaptureKit delivers as non-interleaved 32-bit float.
  private static func pcm(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
    guard let description = sample.formatDescription else { return nil }
    let format = AVAudioFormat(cmAudioFormatDescription: description)
    let copied = try? sample.withAudioBufferList { list, _ -> AVAudioPCMBuffer? in
      guard let shared = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer),
            let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: shared.frameLength)
      else { return nil }
      copy.frameLength = shared.frameLength
      (0..<Int(format.channelCount)).forEach { channel in
        copy.floatChannelData?[channel].update(from: shared.floatChannelData![channel], count: Int(shared.frameLength))
      }
      return copy
    }
    return copied ?? nil
  }
}
