import AVFoundation
import CoreMedia
import Foundation
import os
import PinnaceProtocol
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Encodes the Mac's sound as the phone plays it: AAC-ELD, 48 kHz stereo, 480 samples a packet.
final class AudioEncoder {
  private let output: AVAudioFormat
  private var converter: AVAudioConverter?
  private var waiting: [AVAudioPCMBuffer] = []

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
    if converter == nil {
      converter = AVAudioConverter(from: pcm.format, to: output)
      converter?.bitRate = 128_000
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
